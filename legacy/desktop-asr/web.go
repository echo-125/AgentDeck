package main

import (
	"context"
	"embed"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

//go:embed web/index.html
var webFS embed.FS

type WebServer struct {
	manager *EngineManager
	audio   *AudioServer
	store   *Store
}

func NewWebServer(m *EngineManager, a *AudioServer, s *Store) *WebServer {
	return &WebServer{manager: m, audio: a, store: s}
}

type statePayload struct {
	Models    []ModelInfo  `json:"models"`
	Selected  string       `json:"selected"`
	Engine    EngineStatus `json:"engine"`
	EngineLog []string     `json:"engineLog"`
	Phone     phonePayload `json:"phone"`
	Prompt    string       `json:"prompt"`
	Correct   bool         `json:"correct"`
	Normalize bool         `json:"normalize"`
	Records   []*Record    `json:"records"`
}

type phonePayload struct {
	Connected bool   `json:"connected"`
	IP        string `json:"ip"`
	LastSeen  string `json:"lastSeen"`
}

func (w *WebServer) state() statePayload {
	connected, ip, last := w.audio.SessionInfo()
	correct, prompt := w.audio.Options()
	sp := phonePayload{Connected: connected, IP: ip}
	if !last.IsZero() {
		sp.LastSeen = last.Format("15:04:05")
	}
	return statePayload{
		Models:    w.manager.Models(),
		Selected:  w.manager.Selected(),
		Engine:    w.manager.Status(),
		EngineLog: w.manager.Logs(),
		Phone:     sp,
		Prompt:    prompt,
		Correct:   correct,
		Normalize: w.audio.Normalize(),
		Records:   w.store.List(),
	}
}

func writeJSON(wr http.ResponseWriter, v any) {
	wr.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(wr).Encode(v)
}

func (w *WebServer) Routes() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("/", func(wr http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(wr, r)
			return
		}
		page, err := webFS.ReadFile("web/index.html")
		if err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		wr.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = wr.Write(page)
	})

	mux.HandleFunc("/api/state", func(wr http.ResponseWriter, r *http.Request) {
		writeJSON(wr, w.state())
	})

	mux.HandleFunc("/api/events", func(wr http.ResponseWriter, r *http.Request) {
		flusher, ok := wr.(http.Flusher)
		if !ok {
			http.Error(wr, "streaming unsupported", 500)
			return
		}
		wr.Header().Set("Content-Type", "text/event-stream")
		wr.Header().Set("Cache-Control", "no-cache")
		wr.Header().Set("Connection", "keep-alive")
		ch := w.store.Subscribe()
		defer w.store.Unsubscribe(ch)
		fmt.Fprint(wr, ": connected\n\n")
		flusher.Flush()
		tick := time.NewTicker(20 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-r.Context().Done():
				return
			case <-ch:
				fmt.Fprint(wr, "data: changed\n\n")
				flusher.Flush()
			case <-tick.C:
				fmt.Fprint(wr, ": ping\n\n")
				flusher.Flush()
			}
		}
	})

	mux.HandleFunc("/api/model", func(wr http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(wr, "POST only", 405)
			return
		}
		var body struct{ Name string `json:"name"` }
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		if err := w.manager.SetSelected(body.Name); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		writeJSON(wr, map[string]any{"ok": true, "selected": body.Name})
	})

	mux.HandleFunc("/api/language", func(wr http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(wr, "POST only", 405)
			return
		}
		var body struct{ Lang string `json:"lang"` }
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		if err := w.manager.SetLanguage(body.Lang); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		writeJSON(wr, map[string]any{"ok": true, "language": body.Lang})
	})

	mux.HandleFunc("/api/engine/start", func(wr http.ResponseWriter, r *http.Request) {
		if err := w.manager.Start(); err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		writeJSON(wr, map[string]any{"ok": true})
	})
	mux.HandleFunc("/api/engine/stop", func(wr http.ResponseWriter, r *http.Request) {
		if err := w.manager.Stop(); err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		writeJSON(wr, map[string]any{"ok": true})
	})
	mux.HandleFunc("/api/engine/restart", func(wr http.ResponseWriter, r *http.Request) {
		if err := w.manager.Restart(); err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		writeJSON(wr, map[string]any{"ok": true})
	})

	mux.HandleFunc("/api/options", func(wr http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(wr, "POST only", 405)
			return
		}
		var body struct {
			Correct   bool   `json:"correct"`
			Prompt    string `json:"prompt"`
			Normalize *bool  `json:"normalize"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		w.audio.SetOptions(body.Correct, body.Prompt)
		if body.Normalize != nil {
			w.audio.SetNormalize(*body.Normalize)
		}
		writeJSON(wr, map[string]any{"ok": true})
	})

	mux.HandleFunc("/api/gpu", func(wr http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 4*time.Second)
		defer cancel()
		out, err := exec.CommandContext(ctx, "nvidia-smi",
			"--query-gpu=name,memory.used,memory.total,utilization.gpu",
			"--format=csv,noheader").Output()
		if err != nil {
			http.Error(wr, "nvidia-smi: "+err.Error(), 500)
			return
		}
		wr.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = wr.Write([]byte(strings.TrimSpace(string(out))))
	})

	mux.HandleFunc("/api/audio/", func(wr http.ResponseWriter, r *http.Request) {
		idStr := strings.TrimPrefix(r.URL.Path, "/api/audio/")
		id, err := strconv.ParseInt(idStr, 10, 64)
		if err != nil {
			http.Error(wr, "bad id", 400)
			return
		}
		rec := w.store.Get(id)
		if rec == nil || len(rec.WAV) == 0 {
			http.NotFound(wr, r)
			return
		}
		wr.Header().Set("Content-Type", "audio/wav")
		wr.Header().Set("Content-Length", strconv.Itoa(len(rec.WAV)))
		wr.Header().Set("Accept-Ranges", "none")
		_, _ = wr.Write(rec.WAV)
	})

	mux.HandleFunc("/api/rerun/", func(wr http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(wr, "POST only", 405)
			return
		}
		idStr := strings.TrimPrefix(r.URL.Path, "/api/rerun/")
		id, err := strconv.ParseInt(idStr, 10, 64)
		if err != nil {
			http.Error(wr, "bad id", 400)
			return
		}
		rec := w.store.Get(id)
		if rec == nil || len(rec.WAV) == 0 {
			http.NotFound(wr, r)
			return
		}
		correct, prompt := w.audio.Options()
		ctx, cancel := context.WithTimeout(r.Context(), 120*time.Second)
		defer cancel()
		out, err := w.audio.ReRun(ctx, rec, prompt, correct)
		if err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		writeJSON(wr, out)
	})

	mux.HandleFunc("/api/upload", func(wr http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(wr, "POST only", 405)
			return
		}
		if err := r.ParseMultipartForm(32 << 20); err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		defer file.Close()
		wavBytes, err := io.ReadAll(io.LimitReader(file, 32<<20))
		if err != nil {
			http.Error(wr, err.Error(), 400)
			return
		}
		rate, ch, bits, pcmData, err := WAVInfo(wavBytes)
		if err != nil {
			http.Error(wr, "need a 16-bit PCM WAV: "+err.Error(), 400)
			return
		}
		pre := PreprocessPCM16(pcmData, rate, ch, bits, w.audio.Normalize())
		if pre.Skipped {
			http.Error(wr, pre.Reason, 422)
			return
		}
		wavBytes = PCMToWAV(pre.PCM, rate, ch, bits)
		engine := w.manager.Engine()
		if engine == nil {
			http.Error(wr, "ASR engine not running", 503)
			return
		}
		correct, prompt := w.audio.Options()
		start := time.Now()
		ctx, cancel := context.WithTimeout(r.Context(), 120*time.Second)
		defer cancel()
		raw, err := engine.Transcribe(ctx, wavBytes, prompt)
		elapsed := time.Since(start)
		rec := &Record{
			At:       time.Now(),
			Source:   "upload",
			ClientIP: r.RemoteAddr,
			Model:    engine.Name(),
			Raw:      raw,
			Text:     raw,
			Corrected: correct,
			MS:       elapsed.Milliseconds(),
			Duration: PCMDuration(len(pre.PCM), rate, ch, bits),
			WAV:      wavBytes,
		}
		rec.DurationMS = rec.Duration.Milliseconds()
		if err != nil {
			rec.Err = err.Error()
		} else if correct {
			rec.Text = CorrectTerms(raw)
		}
		w.store.Add(rec)
		if err != nil {
			http.Error(wr, err.Error(), 500)
			return
		}
		writeJSON(wr, rec)
	})

	return mux
}

func logf(format string, args ...any) { log.Printf(format, args...) }
