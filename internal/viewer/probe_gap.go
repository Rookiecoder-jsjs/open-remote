// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/rtp"
)

// An OpenRemote video sample advances its stream's 90 kHz clock. The
// pacer never inserts probes inside an AU and can keep their timestamp
// anchored to the last sent marker. After an emitted marker the only packets with
// its timestamp are therefore empty probes. Don't use the timestamp
// alone: require the same stream, payload type, original T7 format and
// a matching probe on both sides, all within one train's sequence span.
type probeBoundary struct {
	ssrc, timestamp uint32
	marker          uint16
	payloadType     uint8
	valid           bool
}

func (b probeBoundary) contains(p *rtp.Packet) bool {
	return b.valid && p.Padding && !p.Marker && len(p.Payload) == 0 &&
		p.Header.PaddingSize == hostio.VideoProbePaddingBytes && p.Version == 2 &&
		p.SSRC == b.ssrc && p.Timestamp == b.timestamp && p.PayloadType == b.payloadType &&
		p.SequenceNumber-b.marker <= hostio.VideoProbeMaxPackets && p.SequenceNumber != b.marker
}

func (a *videoAssembler) insideProbeTrain(next *rtp.Packet) bool {
	// Keep V1/V2 for an ambiguous edge, a queued packet (even if it
	// arrived out of order), a partial picture or a closed reference gate.
	if !a.started || len(a.pending) != 0 || a.needIDR || a.frame.active || a.tailStalled || !a.probe.contains(next) {
		return false
	}
	gap := a.next - a.probe.marker
	return gap > 1 && gap < next.SequenceNumber-a.probe.marker
}

// A repair may have held up both sides of an inner probe gap. Walk
// only the remaining train, stopping at the first packet of ANY type.
// Do not scan the entire reorder map for each missing padding packet.
func (a *videoAssembler) advanceQueuedProbe() {
	if !a.started || a.needIDR || a.frame.active || a.tailStalled || !a.probe.valid || len(a.pending) == 0 {
		return
	}
	for seq := a.next; seq-a.probe.marker <= hostio.VideoProbeMaxPackets; seq++ {
		if p := a.pending[seq]; p != nil {
			if a.probe.contains(p) {
				a.next = seq
			}
			return
		}
	}
}
