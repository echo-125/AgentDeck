package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestEncodeDecodeRoundTrip(t *testing.T) {
	payload := []byte("hello-pcm")
	enc := EncodeFrame(FrameAudioPCM, payload)
	if len(enc) != 5+len(payload) {
		t.Fatalf("encoded length = %d, want %d", len(enc), 5+len(payload))
	}
	if enc[0] != FrameAudioPCM {
		t.Fatalf("type = %#x", enc[0])
	}
	if got := binary.BigEndian.Uint32(enc[1:5]); got != uint32(len(payload)) {
		t.Fatalf("length prefix = %d, want %d", got, len(payload))
	}

	f, err := ReadFrame(bytes.NewReader(enc))
	if err != nil {
		t.Fatalf("ReadFrame: %v", err)
	}
	if f.Type != FrameAudioPCM || !bytes.Equal(f.Payload, payload) {
		t.Fatalf("round trip mismatch: %#v", f)
	}
}

func TestReadFrameEmptyPayload(t *testing.T) {
	enc := EncodeFrame(FrameAudioStop, nil)
	f, err := ReadFrame(bytes.NewReader(enc))
	if err != nil {
		t.Fatalf("ReadFrame: %v", err)
	}
	if f.Type != FrameAudioStop || len(f.Payload) != 0 {
		t.Fatalf("unexpected frame: %#v", f)
	}
}

func TestReadFrameRejectsOversize(t *testing.T) {
	hdr := make([]byte, 5)
	hdr[0] = FrameAudioPCM
	binary.BigEndian.PutUint32(hdr[1:5], MaxPayload+1)
	if _, err := ReadFrame(bytes.NewReader(hdr)); err != ErrPayloadTooLarge {
		t.Fatalf("err = %v, want ErrPayloadTooLarge", err)
	}
}

func TestReadFrameTruncatedPayload(t *testing.T) {
	enc := EncodeFrame(FrameAudioPCM, []byte("abcd"))
	if _, err := ReadFrame(bytes.NewReader(enc[:7])); err == nil {
		t.Fatal("expected an error for a truncated payload")
	}
}

func TestMultipleFramesInOneStream(t *testing.T) {
	var buf bytes.Buffer
	buf.Write(EncodeFrame(FrameAudioStart, []byte(`{"rate":16000,"ch":1}`)))
	buf.Write(EncodeFrame(FrameAudioPCM, bytes.Repeat([]byte{1, 2}, 800)))
	buf.Write(EncodeFrame(FrameAudioStop, nil))

	types := []byte{FrameAudioStart, FrameAudioPCM, FrameAudioStop}
	for i, want := range types {
		f, err := ReadFrame(&buf)
		if err != nil {
			t.Fatalf("frame %d: %v", i, err)
		}
		if f.Type != want {
			t.Fatalf("frame %d type = %#x, want %#x", i, f.Type, want)
		}
	}
}
