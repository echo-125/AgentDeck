package main

import (
	"bytes"
	"encoding/binary"
	"math"
	"testing"
)

func pcmOf(fn func(i int) float64, n int) []byte {
	out := make([]byte, n*2)
	for i := 0; i < n; i++ {
		v := fn(i)
		if v > 1 {
			v = 1
		} else if v < -1 {
			v = -1
		}
		binary.LittleEndian.PutUint16(out[i*2:i*2+2], uint16(int16(v*32767)))
	}
	return out
}

func TestPreprocessRejectsDigitalSilence(t *testing.T) {
	pcm := make([]byte, 16000*2) // 1 s of zeros
	got := PreprocessPCM16(pcm, 16000, 1, 16, true)
	if !got.Skipped {
		t.Fatalf("expected skip, got %+v", got.Stats)
	}
	if got.Reason != "静音或过短已忽略" {
		t.Fatalf("reason = %q", got.Reason)
	}
}

func TestPreprocessRejectsTooShort(t *testing.T) {
	// 0.2 s of a loud tone: audible but below MinVoiceSeconds.
	pcm := pcmOf(func(i int) float64 { return 0.5 * math.Sin(float64(i)*0.3) }, 3200)
	got := PreprocessPCM16(pcm, 16000, 1, 16, true)
	if !got.Skipped {
		t.Fatalf("expected skip for 0.2s, got voiceMS=%d", got.Stats.VoiceMS)
	}
}

func TestPreprocessKeepsNormalSpeech(t *testing.T) {
	// 1 s tone at 0.5 amplitude surrounded by 0.5 s silence each side.
	silence := make([]byte, 8000)
	voice := pcmOf(func(i int) float64 { return 0.5 * math.Sin(float64(i)*0.3) }, 16000)
	var pcm []byte
	pcm = append(pcm, silence...)
	pcm = append(pcm, voice...)
	pcm = append(pcm, silence...)

	got := PreprocessPCM16(pcm, 16000, 1, 16, false)
	if got.Skipped {
		t.Fatalf("unexpected skip: %s", got.Reason)
	}
	if got.Stats.TrimmedMS >= got.Stats.InputMS {
		t.Fatalf("expected trimming: input=%d trimmed=%d", got.Stats.InputMS, got.Stats.TrimmedMS)
	}
	if got.Stats.VoiceMS < 900 {
		t.Fatalf("voiceMS = %d, want >= 900", got.Stats.VoiceMS)
	}
	// The trimmed clip must keep at least the 1 s of speech plus padding.
	if len(got.PCM) < 16000*2 {
		t.Fatalf("trimmed too aggressively: %d bytes", len(got.PCM))
	}
}

func TestPreprocessNormalizesQuietSpeech(t *testing.T) {
	voice := pcmOf(func(i int) float64 { return 0.10 * math.Sin(float64(i)*0.3) }, 16000)
	pad := make([]byte, 8000)
	var pcm []byte
	pcm = append(pcm, pad...)
	pcm = append(pcm, voice...)
	pcm = append(pcm, pad...)

	off := PreprocessPCM16(pcm, 16000, 1, 16, false)
	on := PreprocessPCM16(pcm, 16000, 1, 16, true)
	if on.Stats.Gain <= 1.0 {
		t.Fatalf("expected gain > 1, got %.2f", on.Stats.Gain)
	}
	if on.Stats.Gain > MaxGain {
		t.Fatalf("gain %.2f exceeded cap %.2f", on.Stats.Gain, MaxGain)
	}
	if peakAbs(pcm16Samples(on.PCM)) <= peakAbs(pcm16Samples(off.PCM)) {
		t.Fatal("normalisation did not raise the peak")
	}
}

func TestPreprocessDoesNotAmplifyPureNoise(t *testing.T) {
	// Low-level but above the silence gate, without any structure: gain must be
	// capped, and the clip must still be treated as voice only if RMS passes.
	pcm := pcmOf(func(i int) float64 { return 0.02 * math.Sin(float64(i)*1.7) }, 32000)
	got := PreprocessPCM16(pcm, 16000, 1, 16, true)
	if got.Stats.Gain > MaxGain+0.001 {
		t.Fatalf("gain %.2f exceeded cap", got.Stats.Gain)
	}
}

func TestPreprocessPassthroughOnBadFormat(t *testing.T) {
	pcm := bytes.Repeat([]byte{1, 2, 3, 4}, 100)
	got := PreprocessPCM16(pcm, 0, 1, 16, true)
	if got.Skipped || !bytes.Equal(got.PCM, pcm) {
		t.Fatal("bad format should pass through untouched")
	}
}
