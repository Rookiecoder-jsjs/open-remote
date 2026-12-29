// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"encoding/binary"
	"sync"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/webrtc/v4"
)

// routeMedia serializes audio and video from the active peer.
type routeMedia struct {
	streamOffer string
	streamID    string
	streamTrial string
	// Assembly time of the frames since the last assembleAverage (ms).
	assembleMu    sync.Mutex
	assembleTotal float64
	assembleCount int

	mu                sync.Mutex
	active            *webrtc.PeerConnection
	activeCodec       string
	out               *output
	meters            *videoCounters
	clock             *frameClock
	receiveTiming     bool
	lastReceiveSample time.Time
	firstPicture      func()
	displayFrame      func(string)
	allowDisplayFrame func(string) bool
}

func (m *routeMedia) videoAV1(pc *webrtc.PeerConnection, format [8]byte, data []byte, first ...time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if pc == nil || pc != m.active || m.activeCodec != "" && m.activeCodec != hostio.CodecAV1 {
		return
	}
	m.meters.frames.Add(1)
	m.meters.bytes.Add(uint64(len(data)))
	frame, id := hostio.AV1DisplayFrame(data)
	if m.allowDisplayFrame != nil && !m.allowDisplayFrame(id) {
		return
	}
	payload := append(format[:], frame...)
	if m.writeVideoSample(hostio.VideoAV1, payload, first) && id != "" && m.displayFrame != nil {
		m.displayFrame(id)
	}
}

func (m *routeMedia) video(pc *webrtc.PeerConnection, data []byte) {
	m.videoForCodec(pc, "", data)
}

func (m *routeMedia) videoForCodec(pc *webrtc.PeerConnection, codec string, data []byte, first ...time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if pc == nil || pc != m.active {
		return
	}
	if codec != "" && m.activeCodec != "" && m.activeCodec != codec {
		return
	}
	picture := hasPictureNAL(data)
	if picture {
		if m.meters.frames.Add(1) == 1 && m.firstPicture != nil {
			m.firstPicture()
		}
	}
	m.meters.bytes.Add(uint64(len(data)))
	if m.clock != nil {
		m.clock.mapFrame(pc, data, time.Now())
	}
	if picture {
		id := hostio.DisplayFrameID(data)
		if m.allowDisplayFrame != nil && !m.allowDisplayFrame(id) {
			return
		}
		if m.streamTrial != "" && codec == hostio.CodecH265 {
			if trial, w, h := hostio.StreamFrame(data); trial == m.streamTrial && hostio.ContainsIDR(data) {
				m.out.event(Event{Kind: "stream-track", ID: trial, Width: w, Height: h})
			}
		}
		if m.writeVideoSample(hostio.Video, data, first) && id != "" && m.displayFrame != nil {
			m.displayFrame(id)
		}
	} else {
		m.writeVideo(data)
	}
}

// Sample one frame per 250 ms. The timestamp is local to this viewer and is
// carried only over the private native IPC, never across machines.
// The header is written separately, without copying the compressed picture.
func (m *routeMedia) writeVideoSample(kind byte, data []byte, first []time.Time) bool {
	now := time.Now()
	if !m.receiveTiming || len(first) == 0 || first[0].IsZero() || now.Sub(m.lastReceiveSample) < 250*time.Millisecond || len(data)+8 > hostio.MaxFrame {
		return m.out.write(kind, data) == nil
	}
	age := now.Sub(first[0])
	clock := localMonotonicNS()
	if age < 0 || age > 10*time.Second || clock <= int64(age) {
		return m.out.write(kind, data) == nil
	}
	timedKind := hostio.VideoTimed
	if kind == hostio.VideoAV1 {
		timedKind = hostio.VideoAV1Timed
	}
	var header [13]byte
	header[0] = timedKind
	binary.BigEndian.PutUint32(header[1:5], uint32(len(data)+8))
	binary.BigEndian.PutUint64(header[5:], uint64(clock-int64(age)))
	m.out.mu.Lock()
	defer m.out.mu.Unlock()
	for _, part := range [][]byte{header[:], data} {
		n, err := m.out.writer.Write(part)
		if err != nil || n != len(part) {
			return false
		}
	}
	m.lastReceiveSample = now
	return true
}

func (m *routeMedia) audio(pc *webrtc.PeerConnection, data []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if pc != nil && pc == m.active {
		m.out.write(hostio.Audio, data)
	}
}

// Only forward data from the active peer.
func (m *routeMedia) withActive(pc *webrtc.PeerConnection, apply func()) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if pc != nil && pc == m.active {
		apply()
	}
}

// Caller holds mu.
func (m *routeMedia) writeVideo(data []byte) bool {
	if m.out.write(hostio.Video, data) != nil {
		return false
	}
	if id := hostio.DisplayFrameID(data); id != "" && m.displayFrame != nil {
		m.displayFrame(id)
	}
	return true
}

// noteAssemble records how long one frame took from its first packet to
// complete (any goroutine).
func (m *routeMedia) noteAssemble(d time.Duration) {
	m.assembleMu.Lock()
	m.assembleTotal += float64(d.Microseconds()) / 1000
	m.assembleCount++
	m.assembleMu.Unlock()
}

// assembleAverage returns the mean since the last call, then starts over.
func (m *routeMedia) assembleAverage() float64 {
	m.assembleMu.Lock()
	defer m.assembleMu.Unlock()
	if m.assembleCount == 0 {
		return 0
	}
	average := m.assembleTotal / float64(m.assembleCount)
	m.assembleTotal, m.assembleCount = 0, 0
	return average
}
