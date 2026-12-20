package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"strings"
	"time"
)

// ASREngine is the single seam every backend implements. Adding Qwen3-ASR or
// sherpa-onnx later means adding one type here and one line in newEngine().
type ASREngine interface {
	// Name is shown in the UI next to every transcript.
	Name() string
	// Transcribe turns a 16 kHz mono WAV into text.
	Transcribe(ctx context.Context, wav []byte, prompt string) (text string, err error)
}

// WhisperHTTPEngine talks to a locally running whisper.cpp server.
type WhisperHTTPEngine struct {
	Endpoint string // e.g. http://127.0.0.1:8181/inference
	Model    string // model file name, for display only
	Language string
	Client   *http.Client
}

func NewWhisperHTTPEngine(endpoint, model, language string) *WhisperHTTPEngine {
	if language == "" {
		language = "auto"
	}
	return &WhisperHTTPEngine{
		Endpoint: endpoint,
		Model:    model,
		Language: language,
		Client: &http.Client{
			// Whisper on a 3070 takes well under a second for short clips, but a
			// cold CUDA context can take several seconds.
			Timeout: 120 * time.Second,
		},
	}
}

func (w *WhisperHTTPEngine) Name() string {
	if w.Model == "" {
		return "whisper.cpp"
	}
	return "whisper.cpp / " + w.Model
}

type whisperResponse struct {
	Text string `json:"text"`
}

func (w *WhisperHTTPEngine) Transcribe(ctx context.Context, wav []byte, prompt string) (string, error) {
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)

	part, err := mw.CreateFormFile("file", "audio.wav")
	if err != nil {
		return "", err
	}
	if _, err := part.Write(wav); err != nil {
		return "", err
	}
	_ = mw.WriteField("temperature", "0")
	_ = mw.WriteField("response_format", "json")
	if w.Language != "" {
		_ = mw.WriteField("language", w.Language)
	}
	if strings.TrimSpace(prompt) != "" {
		_ = mw.WriteField("prompt", prompt)
	}
	if err := mw.Close(); err != nil {
		return "", err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, w.Endpoint, &body)
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())

	resp, err := w.Client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", err
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("whisper HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}

	var parsed whisperResponse
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", fmt.Errorf("decode whisper response: %w", err)
	}
	return strings.TrimSpace(parsed.Text), nil
}
