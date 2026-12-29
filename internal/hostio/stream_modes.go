// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import (
	"bytes"
	"strconv"
	"strings"
)

// The first version negotiates only single-screen SDR HEVC Main. A mode is a
// candidate for a live presentation trial, not a throughput guarantee.
const StreamCapsVersion = 1

type StreamMode struct {
	Width  int `json:"width"`
	Height int `json:"height"`
	FPS    int `json:"fps"`
}

// StreamBlock carries only localizable reason codes for disabled dimensions.
type StreamBlock struct {
	Width  int    `json:"width"`
	Height int    `json:"height"`
	Reason string `json:"reason"`
}

func ValidStreamBlocks(blocks []StreamBlock) bool {
	if len(blocks) > 4 {
		return false
	}
	for i, b := range blocks {
		if !LargeStream(b.Width, b.Height) || (b.Reason != "probing" && b.Reason != "encode" && b.Reason != "unverified") {
			return false
		}
		for _, p := range blocks[:i] {
			if p.Width == b.Width && p.Height == b.Height {
				return false
			}
		}
	}
	return true
}

func LargeStream(w, h int) bool {
	return max(w, h) > 3840 && max(w, h) <= 7680 && min(w, h) >= 360 && min(w, h) <= 4320 && w%2 == 0 && h%2 == 0
}

func ValidStreamModes(modes []StreamMode) bool {
	if len(modes) > 4 {
		return false
	}
	for i, m := range modes {
		if !LargeStream(m.Width, m.Height) || !ValidStreamFPS(m.FPS) {
			return false
		}
		for _, p := range modes[:i] {
			if p.Width == m.Width && p.Height == m.Height {
				return false
			}
		}
	}
	return true
}

func ValidStreamFPS(fps int) bool {
	switch fps {
	case 15, 30, 45, 60, 90, 120, 144, 165, 240:
		return true
	}
	return false
}

// Include the actual desktop (also for a custom ultrawide mode). Fit each
// smaller long edge to the source aspect ratio, rounded down to even pixels.
func StreamCandidates(w, h, fps int) []StreamMode {
	if !LargeStream(w, h) || !ValidStreamFPS(fps) {
		return nil
	}
	var out []StreamMode
	for _, long := range []int{5120, 6016, max(w, h)} {
		if long > max(w, h) || len(out) > 0 && long <= max(out[len(out)-1].Width, out[len(out)-1].Height) {
			continue
		}
		x, y := long, long*min(w, h)/max(w, h) & ^1
		if h > w {
			x, y = y, x
		}
		if LargeStream(x, y) {
			out = append(out, StreamMode{x, y, fps})
		}
	}
	return out
}

func IntersectStreamModes(offer, answer []StreamMode) []StreamMode {
	if !ValidStreamModes(offer) || !ValidStreamModes(answer) {
		return nil
	}
	var out []StreamMode
	for _, e := range offer {
		for _, d := range answer {
			if e.Width == d.Width && e.Height == d.Height {
				e.FPS = min(e.FPS, d.FPS)
				out = append(out, e)
			}
		}
	}
	return out
}

func ValidStreamControl(m QualityMessage) bool {
	if !ValidQualityID(m.ID) {
		return false
	}
	switch m.Kind {
	case "stream-answer":
		return m.StreamCapsVersion == StreamCapsVersion && m.Codec == CodecH265 && ValidStreamModes(m.StreamModes)
	case "video-presented":
		return LargeStream(m.Width, m.Height)
	}
	return false
}

// Keep the trial identity in the same access unit as the new reference.
// The data channel may arrive before or after the key picture.
var streamUUID = []byte("ORStreamFormat01")

func MarkStreamFrame(data []byte, id string, w, h int) []byte {
	if !ValidQualityID(id) || !LargeStream(w, h) {
		return data
	}
	marker := seiMarkerCodec(true, streamUUID, []byte(id+"."+strconv.Itoa(w)+"."+strconv.Itoa(h)))
	if len(data)+len(marker) > MaxFrame-8 {
		return nil
	}
	return append(append(make([]byte, 0, len(data)+len(marker)), marker...), data...)
}
func StreamFrame(data []byte) (id string, w, h int) {
	if !bytes.Contains(data[:min(len(data), 1024)], seiH265) {
		return
	}
	seiPayloads(data, streamUUID, func(payload []byte) bool {
		fields := strings.Split(string(payload), ".")
		if len(fields) != 3 || !ValidQualityID(fields[0]) {
			return false
		}
		x, _ := strconv.Atoi(fields[1])
		y, _ := strconv.Atoi(fields[2])
		if !LargeStream(x, y) {
			return false
		}
		id, w, h = fields[0], x, y
		return true
	})
	return
}
