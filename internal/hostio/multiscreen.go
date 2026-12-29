// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import (
	"encoding/binary"
	"strconv"
	"strings"
)

const (
	MultiScreenChannel   = "multiscreen-v1"
	MultiScreenSlots     = 3
	MultiScreenHeader    = 5
	multiScreenAttribute = "a=x-openremote-multiscreen:1"
)

// DesktopRect is expressed in the host's absolute input coordinate space.
type DesktopRect struct {
	X      int `json:"x"`
	Y      int `json:"y"`
	Width  int `json:"width"`
	Height int `json:"height"`
}

func (r DesktopRect) Valid() bool {
	return r.X >= -131072 && r.X <= 131072 && r.Y >= -131072 && r.Y <= 131072 &&
		r.Width > 0 && r.Width <= 32768 && r.Height > 0 && r.Height <= 32768
}

type MultiScreenTile struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Slot uint8  `json:"slot"` // Zero uses the existing desktop track.
	DesktopRect
}

type MultiScreenLayout struct {
	Kind      string            `json:"kind"`
	Available bool              `json:"available"`
	Epoch     uint32            `json:"epoch,omitempty"`
	Tiles     []MultiScreenTile `json:"tiles,omitempty"`
	Error     string            `json:"error,omitempty"`
}

func (m MultiScreenLayout) Valid() bool {
	if m.Kind != "multiscreen-state" || len(m.Error) > 160 {
		return false
	}
	if m.Epoch == 0 {
		return len(m.Tiles) == 0
	}
	if !m.Available || len(m.Tiles) < 2 || len(m.Tiles) > MultiScreenSlots+1 {
		return false
	}
	seen := make(map[string]bool, len(m.Tiles))
	for i, tile := range m.Tiles {
		if int(tile.Slot) != i || !ValidDisplayID(tile.ID) || seen[tile.ID] ||
			len(tile.Name) == 0 || len(tile.Name) > 160 || !tile.DesktopRect.Valid() {
			return false
		}
		seen[tile.ID] = true
	}
	return true
}

func (m MultiScreenLayout) AcceptsInput(in Input) bool {
	if in.MultiScreenEpoch == 0 {
		return in.TargetDisplay == ""
	}
	if in.MultiScreenEpoch != m.Epoch || in.AtPointer {
		return false
	}
	for _, tile := range m.Tiles {
		if tile.ID == in.TargetDisplay {
			return in.Kind == "move" || in.Kind == "click" || in.Kind == "wheel" || in.Kind == "touch"
		}
	}
	return false
}

func MultiScreenTrack(slot uint8) string { return "multiscreen-" + strconv.Itoa(int(slot)) }

func MultiScreenSlot(track string) uint8 {
	for slot := uint8(1); slot <= MultiScreenSlots; slot++ {
		if track == MultiScreenTrack(slot) {
			return slot
		}
	}
	return 0
}

func AdvertiseMultiScreen(sdp string) string {
	for _, line := range strings.SplitAfter(sdp, "\n") {
		if strings.HasPrefix(line, "t=") && strings.HasSuffix(line, "\n") {
			return strings.Replace(sdp, line, line+multiScreenAttribute+"\r\n", 1)
		}
	}
	return sdp
}

func SupportsMultiScreen(sdp string) bool {
	for _, line := range strings.Split(sdp, "\n") {
		if strings.HasPrefix(line, "m=") {
			return false
		}
		if strings.TrimSuffix(line, "\r") == multiScreenAttribute {
			return true
		}
	}
	return false
}

func PackMultiScreen(slot uint8, epoch uint32, data []byte) []byte {
	packet := make([]byte, MultiScreenHeader+len(data))
	packet[0] = slot
	binary.BigEndian.PutUint32(packet[1:], epoch)
	copy(packet[MultiScreenHeader:], data)
	return packet
}

func ParseMultiScreen(data []byte) (slot uint8, epoch uint32, video []byte, ok bool) {
	if len(data) <= MultiScreenHeader || data[0] < 1 || data[0] > MultiScreenSlots {
		return
	}
	slot, epoch = data[0], binary.BigEndian.Uint32(data[1:])
	return slot, epoch, data[MultiScreenHeader:], epoch != 0
}

// Each access unit is tagged, so late packets cannot reach a replacement
// decoder after a mode switch. Keep this separate from display-v1's marker.
var multiScreenUUID = []byte("ORMultiScreen001")

func MarkMultiScreenFrame(data []byte, epoch uint32) []byte {
	return MarkMultiScreenFrameCodec(data, epoch, IsHEVC(data))
}

func MarkMultiScreenFrameCodec(data []byte, epoch uint32, hevc bool) []byte {
	marker := seiMarkerCodec(hevc, multiScreenUUID, strconv.AppendUint(nil, uint64(epoch), 10))
	return append(marker, data...)
}

func MultiScreenFrameEpoch(data []byte) uint32 {
	var epoch uint32
	seiPayloads(data, multiScreenUUID, func(body []byte) bool {
		value, err := strconv.ParseUint(string(body), 10, 32)
		epoch = uint32(value)
		return err == nil && epoch != 0
	})
	return epoch
}

// MultiScreenStats reports encoded payload at the sender and the total
// video budget. RTP, retransmission and audio overhead are separate.
type MultiScreenStats struct {
	Kind     string                  `json:"kind"`
	Epoch    uint32                  `json:"epoch"`
	Budget   int                     `json:"budget"`
	Estimate int                     `json:"estimate"`
	Screens  []MultiScreenRateSample `json:"screens"`
}

type MultiScreenRateSample struct {
	Display   string  `json:"display"`
	TargetBps int     `json:"targetBps"`
	SentBps   int     `json:"sentBps"`
	FPS       float64 `json:"fps"`
	Encoder   string  `json:"encoder,omitempty"`
	Capture   string  `json:"capture,omitempty"`
}
