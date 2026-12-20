package main

import (
	"encoding/binary"
	"errors"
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
