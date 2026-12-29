// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package mobileviewer

import (
	"bytes"
	"io"
	"testing"

	"github.com/pepedd864/open-remote/internal/hostio"
)

func TestFrameWriterReassemblesChunkedFrames(t *testing.T) {
	var got []hostio.Frame
	w := &frameWriter{onFrame: func(kind byte, data []byte) {
		cp := append([]byte(nil), data...)
		got = append(got, hostio.Frame{Kind: kind, Data: cp})
	}}
	var wire bytes.Buffer
	want := []hostio.Frame{
		{Kind: hostio.Command, Data: []byte(`{"kind":"state","state":"connecting"}`)},
		{Kind: hostio.Video, Data: []byte{0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1e}},
		{Kind: hostio.Audio, Data: []byte{0xf8, 0xff, 0xfe}},
	}
	for _, f := range want {
		if err := hostio.Write(&wire, f); err != nil {
			t.Fatalf("hostio.Write: %v", err)
		}
	}
	raw := wire.Bytes()
	// Feed in awkward 3-byte chunks to verify partial header and body handling.
	for i := 0; i < len(raw); i += 3 {
		end := min(i+3, len(raw))
		if _, err := w.Write(raw[i:end]); err != nil {
			t.Fatalf("Write chunk: %v", err)
		}
	}
	if len(got) != len(want) {
		t.Fatalf("got %d frames, want %d", len(got), len(want))
	}
	for i := range want {
		if got[i].Kind != want[i].Kind || !bytes.Equal(got[i].Data, want[i].Data) {
			t.Fatalf("frame %d = (%d, %x), want (%d, %x)", i, got[i].Kind, got[i].Data, want[i].Kind, want[i].Data)
		}
	}
}

func TestFrameWriterRejectsPeerCallbacksAfterEnd(t *testing.T) {
	frames := make(chan byte, 2)
	w := &frameWriter{onFrame: func(kind byte, _ []byte) {
		frames <- kind
		if kind == KindEnded {
			close(frames)
		}
	}}
	event := hostio.Frame{Kind: hostio.Command, Data: []byte(`{"kind":"cursor-state"}`)}
	if err := hostio.Write(w, event); err != nil {
		t.Fatal(err)
	}
	w.finish()
	w.finish()
	if err := hostio.Write(w, event); err != io.ErrClosedPipe {
		t.Fatalf("late frame error = %v, want %v", err, io.ErrClosedPipe)
	}
	if first, last := <-frames, <-frames; first != hostio.Command || last != KindEnded {
		t.Fatalf("got frame kinds %d, %d, want command then ended", first, last)
	}
}

func TestLineReaderAppendsNewlineAndClosesCleanly(t *testing.T) {
	r := newLineReader(4)
	if !r.push([]byte(`{"kind":"connect"}`)) {
		t.Fatal("push failed")
	}
	if !r.push([]byte("{\"kind\":\"stop\"}\n")) {
		t.Fatal("push 2 failed")
	}
	r.close()
	if r.push([]byte(`{"kind":"late"}`)) {
		t.Fatal("push after close should return false")
	}
	all, err := io.ReadAll(r)
	if err != nil {
		t.Fatalf("ReadAll: %v", err)
	}
	want := "{\"kind\":\"connect\"}\n{\"kind\":\"stop\"}\n"
	if string(all) != want {
		t.Fatalf("got %q, want %q", string(all), want)
	}
}

func TestParseMobileCodecSpec(t *testing.T) {
	codecs, soft := parseMobileCodecSpec("av1,h265,h264")
	if len(codecs) != 3 || codecs[0] != "av1" || codecs[1] != "h265" || codecs[2] != "h264" {
		t.Fatalf("codecs = %v", codecs)
	}
	if len(soft) != 0 {
		t.Fatalf("soft = %v, want empty", soft)
	}
	codecs, soft = parseMobileCodecSpec("h265,h264;soft=h265,h264")
	if len(codecs) != 2 || codecs[0] != "h265" || codecs[1] != "h264" {
		t.Fatalf("codecs = %v", codecs)
	}
	if len(soft) != 2 || soft[0] != "h265" || soft[1] != "h264" {
		t.Fatalf("soft = %v", soft)
	}
}
