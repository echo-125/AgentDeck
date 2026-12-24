// Command vmstream is a simulated phone: it streams a WAV file to the
// desktop-asr TCP port using the exact frame protocol VoiceMicPoC uses.
//
//	go run ./cmd/vmstream -addr 192.168.1.100:7801 -wav selftest.wav
package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"time"
)

const (
	frameAudioStart byte = 0x01
	frameAudioPCM   byte = 0x02
	frameAudioStop  byte = 0x03
	frameResult     byte = 0x04
)

func encode(t byte, payload []byte) []byte {
	b := make([]byte, 5+len(payload))
	b[0] = t
	binary.BigEndian.PutUint32(b[1:5], uint32(len(payload)))
	copy(b[5:], payload)
	return b
}

func readFrame(r io.Reader) (byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(hdr[1:5])
	payload := make([]byte, n)
	if n > 0 {
		if _, err := io.ReadFull(r, payload); err != nil {
			return 0, nil, err
		}
	}
	return hdr[0], payload, nil
}

func main() {
	addr := flag.String("addr", "127.0.0.1:7801", "desktop-asr TCP address")
	wavPath := flag.String("wav", "selftest.wav", "WAV file to stream (16-bit PCM)")
	chunk := flag.Int("chunk", 1600, "PCM bytes per frame (1600 = 50 ms)")
	flag.Parse()

	raw, err := os.ReadFile(*wavPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "read wav: %v\n", err)
		os.Exit(1)
	}
	if len(raw) < 44 || string(raw[0:4]) != "RIFF" {
		fmt.Fprintln(os.Stderr, "not a RIFF WAV")
		os.Exit(1)
	}
	pcm := raw[44:]

	conn, err := net.DialTimeout("tcp", *addr, 5*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dial %s: %v\n", *addr, err)
		os.Exit(1)
	}
	defer conn.Close()

	meta, _ := json.Marshal(map[string]int{"rate": 16000, "ch": 1})
	if _, err := conn.Write(encode(frameAudioStart, meta)); err != nil {
		fmt.Fprintf(os.Stderr, "send start: %v\n", err)
		os.Exit(1)
	}
	sent := 0
	for off := 0; off < len(pcm); off += *chunk {
		end := off + *chunk
		if end > len(pcm) {
			end = len(pcm)
		}
		if _, err := conn.Write(encode(frameAudioPCM, pcm[off:end])); err != nil {
			fmt.Fprintf(os.Stderr, "send pcm: %v\n", err)
			os.Exit(1)
		}
		sent += end - off
		time.Sleep(10 * time.Millisecond) // pacing only; not real-time
	}
	if _, err := conn.Write(encode(frameAudioStop, nil)); err != nil {
		fmt.Fprintf(os.Stderr, "send stop: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("sent %d PCM bytes from %s, waiting for RESULT...\n", sent, *wavPath)

	_ = conn.SetReadDeadline(time.Now().Add(120 * time.Second))
	for {
		t, payload, err := readFrame(conn)
		if err != nil {
			fmt.Fprintf(os.Stderr, "read result: %v\n", err)
			os.Exit(1)
		}
		if t != frameResult {
			continue
		}
		var res struct {
			OK   bool   `json:"ok"`
			Text string `json:"text"`
			MS   int64  `json:"ms"`
			Err  string `json:"err"`
		}
		if err := json.Unmarshal(bytes.TrimSpace(payload), &res); err != nil {
			fmt.Fprintf(os.Stderr, "decode result: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("RESULT ok=%v ms=%d\n  text: %s\n", res.OK, res.MS, res.Text)
		if res.Err != "" {
			fmt.Printf("  err : %s\n", res.Err)
			os.Exit(1)
		}
		return
	}
}
