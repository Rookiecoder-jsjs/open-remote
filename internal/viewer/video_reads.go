// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
)

const (
	videoReceiveMTU   = 1500 // Pion default
	videoBlockSize    = 16
	videoCachedBlocks = 8
)

type videoReadBlock [videoBlockSize]struct {
	wire   [videoReceiveMTU]byte
	packet rtp.Packet
}

type videoReads struct {
	free chan *videoReadBlock

	// Used only by the track reader.
	current *videoReadBlock
	next    int

	// Used only by the assembler.
	held  [videoCachedBlocks]*videoReadBlock
	count int
}

type videoTrackReader interface {
	Read([]byte) (int, interceptor.Attributes, error)
}

// Like TrackRemote.ReadRTP, but the FIFO entry for the final packet transfers
// ownership of its whole block. No waiting for a batch before delivering data.
func (r *videoReads) read(track videoTrackReader) (*rtp.Packet, interceptor.Attributes, *videoReadBlock, error) {
	if r.current == nil {
		select {
		case r.current = <-r.free:
		default:
			r.current = new(videoReadBlock)
		}
	}
	slot := &r.current[r.next]
	n, attrs, err := track.Read(slot.wire[:])
	if err != nil {
		return nil, nil, nil, err
	}
	pkt := &slot.packet
	*pkt = rtp.Packet{}
	if err = pkt.Unmarshal(slot.wire[:n]); err != nil {
		return nil, nil, nil, err
	}
	r.next++
	var end *videoReadBlock
	if r.next == videoBlockSize {
		end, r.current, r.next = r.current, nil, 0
	}
	return pkt, attrs, end, nil
}

// Reordering owns packets and an unfinished HEVC FU can borrow their payloads.
// Once both have drained, emitted frames and FEC copies own all their bytes.
// Extra blocks during a gap or large IDR simply follow normal GC lifetimes.
func (r *videoReads) consumed(end *videoReadBlock, a *videoAssembler) {
	if end != nil && r.count < len(r.held) {
		r.held[r.count] = end
		r.count++
	}
	if r.count == 0 || a.frame.active || len(a.pending) != 0 {
		return
	}
	for i, block := range r.held[:r.count] {
		r.held[i] = nil
		select {
		case r.free <- block:
		default:
		}
	}
	r.count = 0
}
