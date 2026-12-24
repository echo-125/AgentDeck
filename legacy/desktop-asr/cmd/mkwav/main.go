// Command mkwav writes deterministic test WAVs (silence, quiet tone, speech-like).
package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"math"
	"os"
)

func wav(pcm []byte, rate int) []byte {
	out := make([]byte, 44+len(pcm))
	copy(out[0:4], "RIFF")
	binary.LittleEndian.PutUint32(out[4:8], uint32(36+len(pcm)))
	copy(out[8:12], "WAVE")
	copy(out[12:16], "fmt ")
	binary.LittleEndian.PutUint32(out[16:20], 16)
	binary.LittleEndian.PutUint16(out[20:22], 1)
	binary.LittleEndian.PutUint16(out[22:24], 1)
	binary.LittleEndian.PutUint32(out[24:28], uint32(rate))
	binary.LittleEndian.PutUint32(out[28:32], uint32(rate*2))
	binary.LittleEndian.PutUint16(out[32:34], 2)
	binary.LittleEndian.PutUint16(out[34:36], 16)
	copy(out[36:40], "data")
	binary.LittleEndian.PutUint32(out[40:44], uint32(len(pcm)))
	copy(out[44:], pcm)
	return out
}

func main() {
	mode := flag.String("mode", "silence", "silence | quiet | tone")
	out := flag.String("out", "test.wav", "output path")
	secs := flag.Float64("secs", 3.0, "duration")
	flag.Parse()

	const rate = 16000
	n := int(*secs * rate)
	pcm := make([]byte, n*2)
	for i := 0; i < n; i++ {
		var v float64
		switch *mode {
		case "silence":
			v = 0 // exact digital silence
		case "quiet":
			// 0.08 amplitude tone in the middle 60%, silence around it
			if i > n/5 && i < n*4/5 {
				v = 0.08 * math.Sin(2*math.Pi*220*float64(i)/rate)
			}
		default:
			v = 0.5 * math.Sin(2*math.Pi*220*float64(i)/rate)
		}
		binary.LittleEndian.PutUint16(pcm[i*2:i*2+2], uint16(int16(v*32767)))
	}
	if err := os.WriteFile(*out, wav(pcm, rate), 0644); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Printf("wrote %s mode=%s secs=%.1f\n", *out, *mode, *secs)
}
