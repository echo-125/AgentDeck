package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"strings"
	"sync"
	"time"
)

// PhoneSession is one connected deck. Only the newest session is kept; older
// ones are closed, matching the single-console assumption of this project.
type PhoneSession struct {
	conn      net.Conn
	ip        string
	connected time.Time
	lastSeen  time.Time
}

type TCPResult struct {
	OK   bool   `json:"ok"`
	Text string `json:"text"`
	MS   int64  `json:"ms"`
	Err  string `json:"err"`
}

type AudioServer struct {
	mu       sync.Mutex
	session  *PhoneSession
	manager  *EngineManager
	store    *Store
	correct   bool
	prompt    string
	normalize bool
	listener net.Listener
}

func NewAudioServer(m *EngineManager, s *Store) *AudioServer {
	return &AudioServer{manager: m, store: s}
}

func (a *AudioServer) SetOptions(correct bool, prompt string) {
	a.mu.Lock()
	a.correct = correct
	a.prompt = prompt
	a.mu.Unlock()
}

func (a *AudioServer) Options() (bool, string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.correct, a.prompt
}

func (a *AudioServer) SetNormalize(on bool) {
	a.mu.Lock()
	a.normalize = on
	a.mu.Unlock()
}

func (a *AudioServer) Normalize() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.normalize
}

func (a *AudioServer) SessionInfo() (connected bool, ip string, lastSeen time.Time) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.session == nil {
		return false, "", time.Time{}
	}
	return true, a.session.ip, a.session.lastSeen
}

func (a *AudioServer) Listen(addr string) error {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return err
	}
	a.listener = ln
	go a.acceptLoop()
	return nil
}

func (a *AudioServer) Close() {
	if a.listener != nil {
		_ = a.listener.Close()
	}
	a.mu.Lock()
	if a.session != nil {
		_ = a.session.conn.Close()
		a.session = nil
	}
	a.mu.Unlock()
}

func (a *AudioServer) acceptLoop() {
	for {
		conn, err := a.listener.Accept()
		if err != nil {
			return
		}
		go a.serve(conn)
	}
}

func (a *AudioServer) serve(conn net.Conn) {
	ip := conn.RemoteAddr().String()
	if host, _, err := net.SplitHostPort(ip); err == nil {
		ip = host
	}
	sess := &PhoneSession{conn: conn, ip: ip, connected: time.Now(), lastSeen: time.Now()}

	a.mu.Lock()
	old := a.session
	a.session = sess
	a.mu.Unlock()
	if old != nil {
		_ = old.conn.Close()
	}

	defer func() {
		a.mu.Lock()
		if a.session == sess {
			a.session = nil
		}
		a.mu.Unlock()
		_ = conn.Close()
	}()

	var pcm bytes.Buffer
	rate, channels, bits := 16000, 1, 16

	for {
		_ = conn.SetReadDeadline(time.Now().Add(2 * time.Minute))
		f, err := ReadFrame(conn)
		if err != nil {
			if err != io.EOF {
				log.Printf("phone %s: read: %v", ip, err)
			}
			return
		}
		a.mu.Lock()
		sess.lastSeen = time.Now()
		a.mu.Unlock()

		switch f.Type {
		case FramePing:
			_ = writeFrame(conn, FramePong, f.Payload)
		case FrameAudioStart:
			pcm.Reset()
			if len(f.Payload) > 0 {
				var meta struct {
					Rate int `json:"rate"`
					Ch   int `json:"ch"`
				}
				if json.Unmarshal(f.Payload, &meta) == nil {
					if meta.Rate > 0 {
						rate = meta.Rate
					}
					if meta.Ch > 0 {
						channels = meta.Ch
					}
				}
			}
			log.Printf("phone %s: audio start %d Hz %d ch", ip, rate, channels)
		case FrameAudioPCM:
			if len(f.Payload) > 0 {
				pcm.Write(f.Payload)
			}
		case FrameAudioStop:
			data := append([]byte(nil), pcm.Bytes()...)
			pcm.Reset()
			go a.finish(conn, sess, data, rate, channels, bits)
		default:
			log.Printf("phone %s: unknown frame 0x%02x", ip, f.Type)
		}
	}
}

func writeFrame(w io.Writer, t byte, payload []byte) error {
	_, err := w.Write(EncodeFrame(t, payload))
	return err
}

// finish transcribes one utterance and reports back to the phone and the web UI.
func (a *AudioServer) finish(conn net.Conn, sess *PhoneSession, pcm []byte, rate, channels, bits int) {
	if len(pcm) < 320 { // < 10 ms, nothing to do
		a.reply(conn, TCPResult{OK: true, Text: "", Err: "静音或过短已忽略"})
		return
	}
	correct, prompt := a.Options()
	pre := PreprocessPCM16(pcm, rate, channels, bits, a.Normalize())
	if pre.Skipped {
		log.Printf("phone %s: skipped (%s) input=%dms rms=%.4f voice=%dms",
			sess.ip, pre.Reason, pre.Stats.InputMS, pre.Stats.RMS, pre.Stats.VoiceMS)
		a.reply(conn, TCPResult{OK: true, Text: "", Err: pre.Reason})
		return
	}
	engine := a.manager.Engine()
	if engine == nil {
		a.reply(conn, TCPResult{OK: false, Err: "ASR engine not running"})
		return
	}

	wav := PCMToWAV(pre.PCM, rate, channels, bits)
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	raw, err := engine.Transcribe(ctx, wav, prompt)
	elapsed := time.Since(start)

	rec := &Record{
		At:         time.Now(),
		Source:     "phone",
		ClientIP:   sess.ip,
		Model:      engine.Name(),
		Raw:        raw,
		Text:       raw,
		Corrected:  correct,
		MS:         elapsed.Milliseconds(),
		Duration:   PCMDuration(len(pre.PCM), rate, channels, bits),
		DurationMS: PCMDuration(len(pre.PCM), rate, channels, bits).Milliseconds(),
		WAV:        wav,
	}
	if err != nil {
		rec.Err = err.Error()
	} else if correct {
		rec.Text = CorrectTerms(raw)
	}
	a.store.Add(rec)

	if err != nil {
		a.reply(conn, TCPResult{OK: false, Err: err.Error(), MS: rec.MS})
		return
	}
	if strings.TrimSpace(rec.Text) == "" {
		a.reply(conn, TCPResult{OK: true, Text: "", Err: "静音或过短已忽略", MS: rec.MS})
		return
	}
	a.reply(conn, TCPResult{OK: true, Text: rec.Text, MS: rec.MS})
}

func (a *AudioServer) reply(conn net.Conn, r TCPResult) {
	body, _ := json.Marshal(r)
	if err := writeFrame(conn, FrameResult, body); err != nil {
		log.Printf("phone: write result: %v", err)
	}
}

// ReRun transcribes an existing record again, optionally against another model
// and prompt. Used by the web UI for A/B comparisons on the same audio.
func (a *AudioServer) ReRun(ctx context.Context, rec *Record, prompt string, correct bool) (*Record, error) {
	engine := a.manager.Engine()
	if engine == nil {
		return nil, fmt.Errorf("ASR engine not running")
	}
	start := time.Now()
	raw, err := engine.Transcribe(ctx, rec.WAV, prompt)
	elapsed := time.Since(start)
	if err != nil {
		return nil, err
	}
	out := &Record{
		At:         time.Now(),
		Source:     "rerun",
		ClientIP:   rec.ClientIP,
		Model:      engine.Name(),
		Raw:        raw,
		Text:       raw,
		Corrected:  correct,
		MS:         elapsed.Milliseconds(),
		Duration:   rec.Duration,
		DurationMS: rec.DurationMS,
		WAV:        rec.WAV,
	}
	if correct {
		out.Text = CorrectTerms(raw)
	}
	return a.store.Add(out), nil
}

func dialTCP(endpoint string) (net.Conn, error) {
	addr := endpoint
	addr = strings.TrimPrefix(addr, "http://")
	if i := strings.Index(addr, "/"); i >= 0 {
		addr = addr[:i]
	}
	return net.DialTimeout("tcp", addr, 2*time.Second)
}
