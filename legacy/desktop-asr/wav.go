package main

import (
	"encoding/binary"
	"errors"
	"math"
	"time"
)

const WavHeaderSize = 44

// PCMToWAV wraps raw little-endian PCM in a canonical 44-byte RIFF header.
func PCMToWAV(pcm []byte, sampleRate, channels, bits int) []byte {
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	if channels <= 0 {
		channels = 1
	}
	if bits <= 0 {
		bits = 16
	}
	blockAlign := channels * bits / 8
	byteRate := sampleRate * blockAlign

	out := make([]byte, WavHeaderSize+len(pcm))
	copy(out[0:4], "RIFF")
	binary.LittleEndian.PutUint32(out[4:8], uint32(36+len(pcm)))
	copy(out[8:12], "WAVE")
	copy(out[12:16], "fmt ")
	binary.LittleEndian.PutUint32(out[16:20], 16)
	binary.LittleEndian.PutUint16(out[20:22], 1) // PCM
	binary.LittleEndian.PutUint16(out[22:24], uint16(channels))
	binary.LittleEndian.PutUint32(out[24:28], uint32(sampleRate))
	binary.LittleEndian.PutUint32(out[28:32], uint32(byteRate))
	binary.LittleEndian.PutUint16(out[32:34], uint16(blockAlign))
	binary.LittleEndian.PutUint16(out[34:36], uint16(bits))
	copy(out[36:40], "data")
	binary.LittleEndian.PutUint32(out[40:44], uint32(len(pcm)))
	copy(out[44:], pcm)
	return out
}

var ErrBadWAV = errors.New("not a RIFF/WAVE file")

// WAVInfo reads the essentials back out of a WAV byte slice.
func WAVInfo(wav []byte) (sampleRate, channels, bits int, data []byte, err error) {
	if len(wav) < 12 || string(wav[0:4]) != "RIFF" || string(wav[8:12]) != "WAVE" {
		return 0, 0, 0, nil, ErrBadWAV
	}
	pos := 12
	for pos+8 <= len(wav) {
		id := string(wav[pos : pos+4])
		size := int(binary.LittleEndian.Uint32(wav[pos+4 : pos+8]))
		body := pos + 8
		if body > len(wav) {
			break
		}
		switch id {
		case "fmt ":
			if body+16 > len(wav) {
				return 0, 0, 0, nil, ErrBadWAV
			}
			channels = int(binary.LittleEndian.Uint16(wav[body+2 : body+4]))
			sampleRate = int(binary.LittleEndian.Uint32(wav[body+4 : body+8]))
			bits = int(binary.LittleEndian.Uint16(wav[body+14 : body+16]))
		case "data":
			end := body + size
			if end > len(wav) {
				end = len(wav)
			}
			data = wav[body:end]
		}
		next := body + size
		if size%2 == 1 {
			next++
		}
		if next <= pos {
			break
		}
		pos = next
	}
	if sampleRate == 0 || channels == 0 || bits == 0 {
		return 0, 0, 0, nil, ErrBadWAV
	}
	return sampleRate, channels, bits, data, nil
}

// PCMDuration is the playback length of raw PCM.
func PCMDuration(n, sampleRate, channels, bits int) time.Duration {
	block := channels * bits / 8
	if block <= 0 || sampleRate <= 0 {
		return 0
	}
	secs := float64(n) / float64(sampleRate*block)
	return time.Duration(secs * float64(time.Second))
}

// ---------------------------------------------------------------- preprocessing

const (
	// SilenceRMS is the per-frame gate. 0.012 is about -38 dBFS: above room
	// noise, well below normal speech.
	SilenceRMS = 0.012
	// MinVoiceSeconds is the shortest non-silent span worth transcribing.
	MinVoiceSeconds = 0.40
	// TrimPad keeps this much silence around the detected voice region so the
	// first and last phonemes are not clipped.
	TrimPad = 150 * time.Millisecond
	// FrameLen is the analysis window for the energy gate.
	FrameLen = 20 * time.Millisecond
	// NormalizeTarget is the peak we aim for on quiet input.
	NormalizeTarget = 0.75
	// NormalizeTrigger only boosts when the peak is below this fraction.
	NormalizeTrigger = 0.40
	// MaxGain caps the boost so pure noise is never amplified into "speech".
	MaxGain = 6.0
)

// AudioStats describes what the preprocessor did, for the web UI.
type AudioStats struct {
	InputMS   int64   `json:"inputMS"`
	VoiceMS   int64   `json:"voiceMS"`
	TrimmedMS int64   `json:"trimmedMS"`
	RMS       float64 `json:"rms"`
	Peak      float64 `json:"peak"`
	Gain      float64 `json:"gain"`
}

// Preprocessed is the result of the energy gate.
type Preprocessed struct {
	PCM     []byte
	Stats   AudioStats
	Skipped bool
	Reason  string
}

func pcm16Samples(pcm []byte) []int16 {
	n := len(pcm) / 2
	out := make([]int16, n)
	for i := 0; i < n; i++ {
		out[i] = int16(binary.LittleEndian.Uint16(pcm[i*2 : i*2+2]))
	}
	return out
}

func samplesToPCM16(s []int16) []byte {
	out := make([]byte, len(s)*2)
	for i, v := range s {
		binary.LittleEndian.PutUint16(out[i*2:i*2+2], uint16(v))
	}
	return out
}

func frameRMS(s []int16, from, to int) float64 {
	if to <= from {
		return 0
	}
	var sum float64
	for i := from; i < to; i++ {
		v := float64(s[i]) / 32768.0
		sum += v * v
	}
	return math.Sqrt(sum / float64(to-from))
}

func peakAbs(s []int16) float64 {
	var p float64
	for _, v := range s {
		a := math.Abs(float64(v)) / 32768.0
		if a > p {
			p = a
		}
	}
	return p
}

// PreprocessPCM16 trims leading/trailing silence, rejects near-silent or very
// short clips, and (optionally) applies gentle peak normalisation. Input is
// little-endian 16-bit PCM, mono or interleaved.
func PreprocessPCM16(pcm []byte, rate, channels, bits int, normalize bool) Preprocessed {
	fallback := Preprocessed{PCM: pcm}
	if rate <= 0 || channels <= 0 || bits != 16 || len(pcm) < 2 {
		return fallback
	}
	samples := pcm16Samples(pcm)
	frameSamples := int(float64(rate)*FrameLen.Seconds()) * channels
	if frameSamples < channels {
		frameSamples = channels
	}
	frames := len(samples) / frameSamples
	if frames == 0 {
		return Preprocessed{PCM: pcm, Skipped: true, Reason: "静音或过短已忽略"}
	}

	firstVoice, lastVoice := -1, -1
	for f := 0; f < frames; f++ {
		from := f * frameSamples
		if frameRMS(samples, from, from+frameSamples) >= SilenceRMS {
			if firstVoice < 0 {
				firstVoice = f
			}
			lastVoice = f
		}
	}
	voiceFrames := 0
	if firstVoice >= 0 {
		voiceFrames = lastVoice - firstVoice + 1
	}
	voiceMS := int64(float64(voiceFrames) * float64(FrameLen/time.Millisecond))
	overallRMS := frameRMS(samples, 0, len(samples))

	stats := AudioStats{
		InputMS: PCMDuration(len(pcm), rate, channels, bits).Milliseconds(),
		VoiceMS: voiceMS,
		RMS:     overallRMS,
		Peak:    peakAbs(samples),
		Gain:    1.0,
	}

	// Too short or too quiet: do not call Whisper at all.
	if firstVoice < 0 || overallRMS < SilenceRMS || voiceMS < int64(MinVoiceSeconds*1000) {
		return Preprocessed{Stats: stats, Skipped: true, Reason: "静音或过短已忽略"}
	}

	padFrames := int(float64(rate)*TrimPad.Seconds()) / frameSamples
	if padFrames < 1 {
		padFrames = 1
	}
	startFrame := firstVoice - padFrames
	if startFrame < 0 {
		startFrame = 0
	}
	endFrame := lastVoice + 1 + padFrames
	if endFrame > frames {
		endFrame = frames
	}
	trimmed := samples[startFrame*frameSamples : endFrame*frameSamples]
	stats.TrimmedMS = PCMDuration(len(trimmed)*2, rate, channels, bits).Milliseconds()

	// Gentle normalisation for quiet far-field captures.
	if normalize {
		peak := peakAbs(trimmed)
		stats.Peak = peak
		if peak > 0.001 && peak < NormalizeTrigger {
			gain := NormalizeTarget / peak
			if gain > MaxGain {
				gain = MaxGain
			}
			if gain > 1.0 {
				for i, v := range trimmed {
					scaled := float64(v) * gain
					if scaled > 32767 {
						scaled = 32767
					} else if scaled < -32768 {
						scaled = -32768
					}
					trimmed[i] = int16(scaled)
				}
				stats.Gain = gain
				stats.Peak = peakAbs(trimmed)
			}
		}
	}

	return Preprocessed{PCM: samplesToPCM16(trimmed), Stats: stats}
}
