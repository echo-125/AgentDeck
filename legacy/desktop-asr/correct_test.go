package main

import "testing"

func TestCorrectTerms(t *testing.T) {
	cases := []struct{ in, want string }{
		{"open cloud code and run cargo build", "open Claude Code and run cargo build"},
		{"Claude Code please", "Claude Code please"},
		{"run Cargo Build --release", "run cargo build --release"},
		{"switch to dsh and run git rebase", "switch to DSH and run git rebase"},
		{"use deepseek with whisper on iphone 4s", "use DeepSeek with Whisper on iPhone 4s"},
		{"", ""},
	}
	for _, c := range cases {
		if got := CorrectTerms(c.in); got != c.want {
			t.Errorf("CorrectTerms(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestCorrectTermsIdempotent(t *testing.T) {
	once := CorrectTerms("open cloud code, run Cargo Build")
	twice := CorrectTerms(once)
	if once != twice {
		t.Fatalf("not idempotent: %q vs %q", once, twice)
	}
}
