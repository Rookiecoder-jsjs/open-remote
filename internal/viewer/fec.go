// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"encoding/binary"
	"sync"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/rtp"
)

const (
	fecRingSize       = 256
	fecMaxPending     = 64
	fecRecoveredQueue = 128
)

type fecMediaCopy struct {
	seq     int64
	ts      uint32
	valid   bool
	marker  bool
	pt      uint8
	payload []byte
}

type fecParityGroup struct {
	end     int64 // extended sequence when queued, not when replayed
	ssrc    uint32
	baseSeq uint16
	count   int
	xorTS   uint32
	xorLen  uint16
	xorMPT  byte
	xorBuf  []byte
}

type fecStreamReceiver struct {
	latest  int64
	ssrc    uint32
	ring    [fecRingSize]fecMediaCopy
	pending []fecParityGroup
	out     chan *rtp.Packet
}

// fecReceiver reconstructs missing video RTP packets from "fec-v1" XOR parity
// messages and injects recovered packets immediately (0 ms NACK wait) into
// receiveVideoFrames. Shared by all native Go viewers (macOS/Windows/Android/iOS);
// completely inert when connected to legacy hosts that do not open "fec-v1".
type fecReceiver struct {
	mu      sync.Mutex
	streams map[uint32]*fecStreamReceiver
}

var viewerFECs sync.Map // map[*webrtc.PeerConnection]*fecReceiver

func newFECReceiver() *fecReceiver {
	return &fecReceiver{streams: make(map[uint32]*fecStreamReceiver)}
}

func (r *fecReceiver) getOrCreateLocked(ssrc uint32) *fecStreamReceiver {
	st := r.streams[ssrc]
	if st == nil {
		st = &fecStreamReceiver{ssrc: ssrc}
		r.streams[ssrc] = st
	}
	return st
}

// attach registers the live recovery channel for a video track's SSRC.
func (r *fecReceiver) attach(ssrc uint32) <-chan *rtp.Packet {
	r.mu.Lock()
	defer r.mu.Unlock()
	st := r.getOrCreateLocked(ssrc)
	st.out = make(chan *rtp.Packet, fecRecoveredQueue)
	return st.out
}

func (r *fecReceiver) detach(ssrc uint32) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.streams, ssrc)
}

func (r *fecReceiver) onMedia(pkt *rtp.Packet) {
	if r == nil || pkt == nil || len(pkt.Payload) == 0 {
		return
	}
	r.mu.Lock()
	st := r.getOrCreateLocked(pkt.SSRC)
	if !st.store(pkt) || !st.mayComplete(pkt.SequenceNumber) {
		r.mu.Unlock()
		return
	}
	recovered := st.tryRecoverPending()
	out := st.out
	r.mu.Unlock()

	if out != nil {
		for _, rec := range recovered {
			select {
			case out <- rec:
			default:
			}
		}
	}
}

func (r *fecReceiver) onFEC(raw []byte) {
	if r == nil || len(raw) <= hostio.FECHeaderLen {
		return
	}
	if raw[0] != hostio.FECVersion {
		return
	}
	count := int(raw[1])
	if count <= 0 || count > 32 {
		return
	}
	g := fecParityGroup{
		baseSeq: binary.BigEndian.Uint16(raw[2:4]),
		ssrc:    binary.BigEndian.Uint32(raw[4:8]),
		count:   count,
		xorTS:   binary.BigEndian.Uint32(raw[8:12]),
		xorLen:  binary.BigEndian.Uint16(raw[12:14]),
		xorMPT:  raw[14],
		xorBuf:  raw[hostio.FECHeaderLen:], // borrowed only until onFEC returns
	}

	r.mu.Lock()
	st := r.getOrCreateLocked(g.ssrc)
	g.end = st.sequence(g.baseSeq) + int64(g.count-1)
	var recovered []*rtp.Packet
	if pkt, state := st.evaluate(g); state == fecRecovered {
		st.store(pkt)
		recovered = append(recovered, pkt)
		recovered = append(recovered, st.tryRecoverPending()...)
	} else if state == fecNeedMore {
		// Only an incomplete group outlives the DataChannel callback.
		g.xorBuf = append([]byte(nil), g.xorBuf...)
		st.pending = append(st.pending, g)
		if len(st.pending) > fecMaxPending {
			st.pending[0] = fecParityGroup{}
			st.pending = st.pending[1:]
		}
	}
	out := st.out
	r.mu.Unlock()

	if out != nil {
		for _, rec := range recovered {
			select {
			case out <- rec:
			default:
			}
		}
	}
}

type fecEvalState int

const (
	fecComplete fecEvalState = iota
	fecRecovered
	fecNeedMore
	fecInvalid
)

// Map a 16-bit RTP sequence to the cycle nearest the media frontier.
// The first observation can be parity arriving ahead of the media.
// Only media advances the frontier. Reordered packets must not rewind it.
func (st *fecStreamReceiver) sequence(seq uint16) int64 {
	if st.latest == 0 {
		st.latest = 1<<16 + int64(seq)
	}
	return st.latest + int64(int16(seq-uint16(st.latest)))
}

// A pending group must not become valid again one full cycle later.
// V2 cannot use a repair that far behind even at its largest window.
func (st *fecStreamReceiver) obsolete(end int64) bool {
	return st.latest-end > maxHighRateReorder
}

func (st *fecStreamReceiver) store(pkt *rtp.Packet) bool {
	seq := st.sequence(pkt.SequenceNumber)
	st.latest = max(st.latest, seq)
	slot := &st.ring[pkt.SequenceNumber%fecRingSize]
	if slot.valid && slot.seq == seq {
		return false
	}
	// Only the locked FEC receiver reads this slot. Media and recovered
	// packets can both outlive a ring wrap, so never retain their buffers.
	cp := slot.payload
	if cap(cp) < len(pkt.Payload) || cap(cp) > videoReceiveMTU {
		cp = make([]byte, len(pkt.Payload))
	} else {
		cp = cp[:len(pkt.Payload)]
	}
	copy(cp, pkt.Payload)
	*slot = fecMediaCopy{
		valid:   true,
		seq:     seq,
		ts:      pkt.Timestamp,
		marker:  pkt.Marker,
		pt:      pkt.PayloadType,
		payload: cp,
	}
	return true
}

func (st *fecStreamReceiver) lookup(seq uint16) *fecMediaCopy {
	slot := &st.ring[seq%fecRingSize]
	if slot.valid && slot.seq == st.sequence(seq) {
		return slot
	}
	return nil
}

func (st *fecStreamReceiver) evaluate(g fecParityGroup) (*rtp.Packet, fecEvalState) {
	if st.obsolete(g.end) {
		return nil, fecInvalid
	}
	missingCount := 0
	var missingSeq uint16
	for i := 0; i < g.count; i++ {
		seq := g.baseSeq + uint16(i)
		if st.lookup(seq) == nil {
			missingCount++
			missingSeq = seq
			if missingCount > 1 {
				return nil, fecNeedMore
			}
		}
	}
	if missingCount == 0 {
		return nil, fecComplete
	}
	ts := g.xorTS
	plen := g.xorLen
	mpt := g.xorMPT
	buf := make([]byte, len(g.xorBuf))
	copy(buf, g.xorBuf)
	for i := 0; i < g.count; i++ {
		seq := g.baseSeq + uint16(i)
		if seq == missingSeq {
			continue
		}
		m := st.lookup(seq)
		ts ^= m.ts
		plen ^= uint16(len(m.payload))
		mmpt := m.pt & 0x7F
		if m.marker {
			mmpt |= 0x80
		}
		mpt ^= mmpt
		limit := min(len(buf), len(m.payload))
		for j := 0; j < limit; j++ {
			buf[j] ^= m.payload[j]
		}
	}
	if int(plen) == 0 || int(plen) > len(buf) {
		return nil, fecInvalid
	}
	// The private scratch is now the recovered payload. Cap the slice
	// and avoid retaining oversized parity for a small packet.
	payload := buf[:plen:plen]
	if len(buf) > videoReceiveMTU {
		payload = append([]byte(nil), payload...)
	}
	return &rtp.Packet{
		Header: rtp.Header{
			Version:        2,
			Marker:         mpt&0x80 != 0,
			PayloadType:    mpt & 0x7F,
			SequenceNumber: missingSeq,
			Timestamp:      ts,
			SSRC:           g.ssrc,
		},
		Payload: payload,
	}, fecRecovered
}

// A pending group needs at least two packets. Only a newly stored
// member can change that. Once a recovery starts, keep the full cascade
// for overlapping groups. The uint16 difference handles sequence wrap.
func (st *fecStreamReceiver) mayComplete(seq uint16) bool {
	for i := range st.pending {
		g := &st.pending[i]
		if st.obsolete(g.end) || int(seq-g.baseSeq) < g.count {
			return true
		}
	}
	return false
}

func (st *fecStreamReceiver) tryRecoverPending() []*rtp.Packet {
	var all []*rtp.Packet
	for {
		progressed := false
		keep := st.pending[:0]
		for _, g := range st.pending {
			pkt, state := st.evaluate(g)
			switch state {
			case fecRecovered:
				st.store(pkt)
				all = append(all, pkt)
				progressed = true
			case fecNeedMore:
				keep = append(keep, g)
			}
		}
		clear(st.pending[len(keep):])
		st.pending = keep
		if !progressed {
			break
		}
	}
	return all
}
