package main

import (
	"bytes"
	"encoding/binary"
	"testing"
	"time"
)

func TestPCMToWAVHeader(t *testing.T) {
	pcm := bytes.Repeat([]byte{0x11, 0x22}, 16000) // 1 s @ 16 kHz mono 16-bit
	wav := PCMToWAV(pcm, 16000, 1, 16)

	if len(wav) != WavHeaderSize+len(pcm) {
		t.Fatalf("len = %d, want %d", len(wav), WavHeaderSize+len(pcm))
	}
	if string(wav[0:4]) != "RIFF" || string(wav[8:12]) != "WAVE" {
		t.Fatal("missing RIFF/WAVE magic")
	}
	if got := binary.LittleEndian.Uint32(wav[4:8]); got != uint32(36+len(pcm)) {
		t.Fatalf("RIFF size = %d", got)
	}
	if string(wav[12:16]) != "fmt " || string(wav[36:40]) != "data" {
		t.Fatal("missing fmt/data chunks")
	}
	if got := binary.LittleEndian.Uint16(wav[20:22]); got != 1 {
		t.Fatalf("audio format = %d, want 1 (PCM)", got)
	}
	if got := binary.LittleEndian.Uint16(wav[22:24]); got != 1 {
		t.Fatalf("channels = %d", got)
	}
	if got := binary.LittleEndian.Uint32(wav[24:28]); got != 16000 {
		t.Fatalf("sample rate = %d", got)
	}
	if got := binary.LittleEndian.Uint32(wav[28:32]); got != 32000 {
		t.Fatalf("byte rate = %d", got)
	}
	if got := binary.LittleEndian.Uint16(wav[32:34]); got != 2 {
		t.Fatalf("block align = %d", got)
	}
	if got := binary.LittleEndian.Uint16(wav[34:36]); got != 16 {
		t.Fatalf("bits = %d", got)
	}
	if got := binary.LittleEndian.Uint32(wav[40:44]); got != uint32(len(pcm)) {
		t.Fatalf("data size = %d", got)
	}
	if !bytes.Equal(wav[44:], pcm) {
		t.Fatal("payload bytes changed")
	}
}

func TestWAVInfoRoundTrip(t *testing.T) {
	pcm := bytes.Repeat([]byte{0x33, 0x44}, 8000)
	wav := PCMToWAV(pcm, 16000, 1, 16)

	rate, ch, bits, data, err := WAVInfo(wav)
	if err != nil {
		t.Fatalf("WAVInfo: %v", err)
	}
	if rate != 16000 || ch != 1 || bits != 16 {
		t.Fatalf("fmt = %d/%d/%d", rate, ch, bits)
	}
	if !bytes.Equal(data, pcm) {
		t.Fatal("data mismatch")
	}
}

func TestWAVInfoRejectsGarbage(t *testing.T) {
	if _, _, _, _, err := WAVInfo([]byte("not a wav at all")); err != ErrBadWAV {
		t.Fatalf("err = %v, want ErrBadWAV", err)
	}
}

func TestPCMDuration(t *testing.T) {
	// 16000 samples * 2 bytes = 32000 bytes = exactly 1 second.
	if got := PCMDuration(32000, 16000, 1, 16); got != time.Second {
		t.Fatalf("duration = %v, want 1s", got)
	}
	if got := PCMDuration(0, 16000, 1, 16); got != 0 {
		t.Fatalf("empty duration = %v", got)
	}
}
