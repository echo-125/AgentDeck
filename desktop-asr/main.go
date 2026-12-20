package main

import (
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

// DefaultPrompt is the built-in hotword list: simplified Chinese plus the
// programming terms this project actually says out loud.
const DefaultPrompt = "以下是简体中文与英文编程术语混合的语音指令，请准确输出标点。DSH, DeepSeek Harness, Claude Code, Codex, Spring Boot, FastAPI, Rust, Go, Java, Python, Objective-C, iOS 6, git rebase, cargo build, Makefile, Docker, SQL, API。"

type config struct {
	tcpAddr    string
	httpAddr   string
	whisperExe string
	modelDir   string
	whisperPort int
	autoStart  bool
}

func parseFlags() config {
	var c config
	flag.StringVar(&c.tcpAddr, "tcp", "0.0.0.0:7801", "phone audio TCP listen address")
	flag.StringVar(&c.httpAddr, "http", "127.0.0.1:7890", "web console listen address")
	flag.StringVar(&c.whisperExe, "whisper", defaultWhisperExe(), "path to whisper-server.exe")
	flag.StringVar(&c.modelDir, "models", defaultModelDir(), "directory containing ggml ASR models")
	flag.IntVar(&c.whisperPort, "whisper-port", 8181, "port for the managed whisper-server")
	flag.BoolVar(&c.autoStart, "autostart", true, "start whisper-server on launch")
	flag.Parse()
	return c
}

func defaultWhisperExe() string {
	if v := os.Getenv("WHISPER_SERVER_EXE"); v != "" {
		return v
	}
	return `E:\LlamaModels\runtime\whisper\bin\whisper-server.exe`
}

func defaultModelDir() string {
	if v := os.Getenv("WHISPER_MODEL_DIR"); v != "" {
		return v
	}
	return `E:\LlamaModels\models`
}

func lanIP() string {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return "127.0.0.1"
	}
	var fallback string
	for _, a := range addrs {
		ipnet, ok := a.(*net.IPNet)
		if !ok || ipnet.IP.IsLoopback() {
			continue
		}
		ip4 := ipnet.IP.To4()
		if ip4 == nil {
			continue
		}
		s := ip4.String()
		if strings.HasPrefix(s, "192.168.") || strings.HasPrefix(s, "10.") {
			return s
		}
		if fallback == "" {
			fallback = s
		}
	}
	if fallback != "" {
		return fallback
	}
	return "127.0.0.1"
}

func main() {
	log.SetFlags(log.Ltime)
	cfg := parseFlags()

	manager := NewEngineManager(cfg.whisperExe, cfg.modelDir, cfg.whisperPort)
	models, err := manager.ScanModels()
	if err != nil {
		log.Printf("model scan failed: %v", err)
	} else {
		log.Printf("found %d ASR model(s) in %s", len(models), cfg.modelDir)
		for _, m := range models {
			log.Printf("  - %s (%.0f MB)", m.Name, float64(m.Size)/1048576)
		}
	}

	store := NewStore()
	audio := NewAudioServer(manager, store)
	audio.SetOptions(true, DefaultPrompt)
	audio.SetNormalize(true)

	if err := audio.Listen(cfg.tcpAddr); err != nil {
		log.Fatalf("TCP listen %s failed: %v", cfg.tcpAddr, err)
	}
	log.Printf("phone audio TCP listening on %s", cfg.tcpAddr)

	web := NewWebServer(manager, audio, store)
	srv := &http.Server{
		Addr:              cfg.httpAddr,
		Handler:           web.Routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("web server: %v", err)
		}
	}()

	ip := lanIP()
	fmt.Println()
	fmt.Println("=================================================")
	fmt.Printf("  LAN IP for the phone : %s\n", ip)
	fmt.Printf("  Phone TCP endpoint   : %s:%s\n", ip, portOf(cfg.tcpAddr))
	fmt.Printf("  Web console          : http://127.0.0.1:%s\n", portOf(cfg.httpAddr))
	fmt.Println("=================================================")
	fmt.Println()

	if cfg.autoStart {
		go func() {
			if err := manager.Start(); err != nil {
				log.Printf("autostart whisper failed: %v", err)
				return
			}
			log.Printf("whisper-server starting with %s ...", manager.Selected())
			if err := manager.WaitReady(nil); err != nil {
				log.Printf("whisper readiness: %v", err)
				return
			}
			log.Printf("whisper-server ready at %s", manager.Endpoint())
		}()
	}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	<-stop
	log.Printf("shutting down")
	audio.Close()
	_ = manager.Stop()
}

func portOf(addr string) string {
	if i := strings.LastIndex(addr, ":"); i >= 0 {
		return addr[i+1:]
	}
	return addr
}

