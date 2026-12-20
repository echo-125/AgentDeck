package main

import (
	"encoding/binary"
	"errors"
	"io"
)

// Wire protocol: [1B type][4B big-endian payload length][payload]
const (
	FrameAudioStart byte = 0x01
	FrameAudioPCM   byte = 0x02
	FrameAudioStop  byte = 0x03
	FrameResult     byte = 0x04
	FramePing       byte = 0x05
	FramePong       byte = 0x06
)

// MaxPayload bounds a single frame; 4 MiB is far above a 60 s PCM chunk.
const MaxPayload = 4 << 20

var (
	ErrPayloadTooLarge = errors.New("frame payload too large")
	ErrUnknownFrame    = errors.New("unknown frame type")
)

type Frame struct {
	Type    byte
	Payload []byte
}

func EncodeFrame(t byte, payload []byte) []byte {
	b := make([]byte, 5+len(payload))
	b[0] = t
	binary.BigEndian.PutUint32(b[1:5], uint32(len(payload)))
	copy(b[5:], payload)
	return b
}

func ReadFrame(r io.Reader) (Frame, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return Frame{}, err
	}
	n := binary.BigEndian.Uint32(hdr[1:5])
	if n > MaxPayload {
		return Frame{}, ErrPayloadTooLarge
	}
	f := Frame{Type: hdr[0]}
	if n > 0 {
		f.Payload = make([]byte, n)
		if _, err := io.ReadFull(r, f.Payload); err != nil {
			return Frame{}, err
		}
	}
	return f, nil
}
