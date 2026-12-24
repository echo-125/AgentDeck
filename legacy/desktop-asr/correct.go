package main

import (
	"regexp"
	"strings"
)

// termRule is one deterministic post-ASR fix. Keeping these explicit (instead of
// asking an LLM) makes the result reproducible while comparing models.
type termRule struct {
	re   *regexp.Regexp
	repl string
}

var termRules = []termRule{
	// Product names that whisper reliably mis-cases or splits.
	{regexp.MustCompile(`(?i)\bcloud\s*code\b`), "Claude Code"},
	{regexp.MustCompile(`(?i)\bclaude\s+code\b`), "Claude Code"},
	{regexp.MustCompile(`(?i)\bcodex\b`), "Codex"},
	{regexp.MustCompile(`(?i)\bdsh\b`), "DSH"},
	{regexp.MustCompile(`(?i)\bdeepseek\b`), "DeepSeek"},
	{regexp.MustCompile(`(?i)\bwhisper\b`), "Whisper"},
	{regexp.MustCompile(`(?i)\biphone\s*4\s*s\b`), "iPhone 4s"},
	{regexp.MustCompile(`(?i)\bios\s*6\.1\.3\b`), "iOS 6.1.3"},
	{regexp.MustCompile(`(?i)\bllama\b`), "llama"},
	// Command casing.
	{regexp.MustCompile(`(?i)\bcargo\s+build\b`), "cargo build"},
	{regexp.MustCompile(`(?i)\bcargo\s+test\b`), "cargo test"},
	{regexp.MustCompile(`(?i)\bgit\s+rebase\b`), "git rebase"},
	{regexp.MustCompile(`(?i)\bgit\s+commit\b`), "git commit"},
	{regexp.MustCompile(`(?i)\bgo\s+build\b`), "go build"},
	{regexp.MustCompile(`(?i)\bnpm\s+install\b`), "npm install"},
	{regexp.MustCompile(`(?i)\bdocker\s+compose\b`), "docker compose"},
}

// CorrectTerms applies every rule in order. It is deliberately idempotent so a
// re-run over an already-corrected transcript changes nothing.
func CorrectTerms(s string) string {
	out := s
	for _, r := range termRules {
		out = r.re.ReplaceAllString(out, r.repl)
	}
	return strings.TrimSpace(out)
}
