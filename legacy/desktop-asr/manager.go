package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ModelInfo is one ASR model file discovered on disk.
type ModelInfo struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Size int64  `json:"size"`
}

type EngineStatus struct {
	Running  bool   `json:"running"`
	Model    string `json:"model"`
	Language string `json:"language"`
	Port     int    `json:"port"`
	Endpoint string `json:"endpoint"`
	Started  string `json:"started"`
	LastErr  string `json:"lastErr"`
}

// EngineManager owns the whisper-server child process and the selected model.
type EngineManager struct {
	mu       sync.Mutex
	binPath  string
	modelDir string
	port     int
	models   []ModelInfo
	selected string
	proc     *exec.Cmd
	started  time.Time
	language string
	lastErr  string
	logs     []string
	engine   ASREngine
}

func NewEngineManager(binPath, modelDir string, port int) *EngineManager {
	return &EngineManager{binPath: binPath, modelDir: modelDir, port: port, language: "zh"}
}

var ggmlRe = regexp.MustCompile(`(?i)^(ggml-.*\.bin|.*\.gguf|.*\.onnx)$`)

// ScanModels lists candidate ASR model files under the model directory.
func (m *EngineManager) ScanModels() ([]ModelInfo, error) {
	entries, err := os.ReadDir(m.modelDir)
	if err != nil {
		return nil, err
	}
	var out []ModelInfo
	for _, e := range entries {
		if e.IsDir() || !ggmlRe.MatchString(e.Name()) {
			continue
		}
		// The 3B instruct GGUF is an LLM, not an ASR model.
		if strings.Contains(strings.ToLower(e.Name()), "instruct") {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		out = append(out, ModelInfo{Name: e.Name(), Path: filepath.Join(m.modelDir, e.Name()), Size: info.Size()})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	m.mu.Lock()
	m.models = out
	if m.selected == "" && len(out) > 0 {
		// Prefer the turbo model when present.
		for _, mo := range out {
			if strings.Contains(mo.Name, "turbo") {
				m.selected = mo.Name
				break
			}
		}
		if m.selected == "" {
			m.selected = out[0].Name
		}
	}
	m.mu.Unlock()
	return out, nil
}

func (m *EngineManager) Models() []ModelInfo {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]ModelInfo, len(m.models))
	copy(out, m.models)
	return out
}

func (m *EngineManager) Selected() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.selected
}

func (m *EngineManager) SetSelected(name string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, mo := range m.models {
		if mo.Name == name {
			m.selected = name
			return nil
		}
	}
	return fmt.Errorf("unknown model %q", name)
}

// SetLanguage switches the whisper decoder language. Takes effect on restart.
func (m *EngineManager) SetLanguage(lang string) error {
	if lang != "zh" && lang != "auto" {
		return fmt.Errorf("unsupported language %q (use zh or auto)", lang)
	}
	m.mu.Lock()
	m.language = lang
	m.mu.Unlock()
	return nil
}

func (m *EngineManager) Language() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.language
}

func (m *EngineManager) Endpoint() string {
	return fmt.Sprintf("http://127.0.0.1:%d/inference", m.port)
}

func (m *EngineManager) Status() EngineStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	st := EngineStatus{
		Running:  m.proc != nil,
		Model:    m.selected,
		Language: m.language,
		Port:     m.port,
		Endpoint: m.Endpoint(),
		LastErr:  m.lastErr,
	}
	if !m.started.IsZero() {
		st.Started = m.started.Format("15:04:05")
	}
	return st
}

func (m *EngineManager) Engine() ASREngine {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.engine
}

func (m *EngineManager) Start() error {
	m.mu.Lock()
	if m.proc != nil {
		m.mu.Unlock()
		return nil
	}
	if m.selected == "" {
		m.mu.Unlock()
		return errors.New("no ASR model selected")
	}
	modelPath := filepath.Join(m.modelDir, m.selected)
	lang := m.language
	if lang == "" {
		lang = "zh"
	}
	args := []string{
		"-m", modelPath,
		"--host", "127.0.0.1",
		"--port", strconv.Itoa(m.port),
		"-l", lang,
		"-nf", // no temperature fallback: stops the repeat/hallucination loop
		"-t", "6",
	}
	cmd := exec.Command(m.binPath, args...)
	cmd.Dir = filepath.Dir(m.binPath)

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		m.mu.Unlock()
		return err
	}
	cmd.Stderr = cmd.Stdout
	if err := cmd.Start(); err != nil {
		m.mu.Unlock()
		return err
	}
	m.proc = cmd
	m.started = time.Now()
	m.lastErr = ""
	m.logs = nil
	m.engine = NewWhisperHTTPEngine(m.Endpoint(), m.selected, "auto")
	m.mu.Unlock()

	go m.pump(stdout)
	go func() {
		err := cmd.Wait()
		m.mu.Lock()
		if m.proc == cmd {
			m.proc = nil
		}
		if err != nil {
			m.lastErr = err.Error()
		}
		m.mu.Unlock()
	}()
	return nil
}

func (m *EngineManager) pump(r interface{ Read([]byte) (int, error) }) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		m.mu.Lock()
		m.logs = append(m.logs, line)
		if len(m.logs) > 200 {
			m.logs = m.logs[len(m.logs)-200:]
		}
		m.mu.Unlock()
	}
}

func (m *EngineManager) Logs() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]string, len(m.logs))
	copy(out, m.logs)
	return out
}

func (m *EngineManager) Stop() error {
	m.mu.Lock()
	cmd := m.proc
	m.proc = nil
	m.mu.Unlock()
	if cmd == nil || cmd.Process == nil {
		return nil
	}
	_ = cmd.Process.Kill()
	_, _ = cmd.Process.Wait()
	return nil
}

func (m *EngineManager) Restart() error {
	if err := m.Stop(); err != nil {
		return err
	}
	time.Sleep(300 * time.Millisecond)
	return m.Start()
}

// WaitReady polls the whisper endpoint until it accepts connections.
func (m *EngineManager) WaitReady(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	deadline := time.Now().Add(90 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}
		if m.Status().Running {
			// A TCP dial is enough; the endpoint has no health route.
			if conn, err := dialTCP(m.Endpoint()); err == nil {
				_ = conn.Close()
				return nil
			}
		}
		time.Sleep(400 * time.Millisecond)
	}
	return errors.New("whisper server did not become ready in 90s")
}
