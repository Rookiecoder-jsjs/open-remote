// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package gcc

import (
	"slices"
	"time"

	"github.com/pepedd864/open-remote/internal/agent/gcc/internal/cc"
)

// Sparse desktop traffic can drain between frames. The minimum one-way
// delay then stays flat even though a large picture will overflow the path.
// Compare packet spacing within short media trains on the two clocks.
type burstGuard struct {
	rate, candidate, confirmations int
	last, until                    time.Time
}

func stretchedMediaRate(acks []cc.Acknowledgment, rate int) int {
	var first, prev cc.Acknowledgment
	var samples [16]int
	n, bits, gaps := 0, 0, 0
	finish := func() {
		if gaps < 3 || bits < 32_000 || n == len(samples) {
			return
		}
		sent := prev.Departure.Sub(first.Departure)
		received := prev.Arrival.Sub(first.Arrival)
		if received < 5*time.Millisecond || received < 2*sent || received > 80*time.Millisecond {
			return
		}
		bps := int(time.Duration(bits) * time.Second / received)
		if bps < rate*7/10 {
			samples[n] = bps
			n++
		}
	}
	for _, ack := range acks {
		if ack.Probe || ack.Arrival.IsZero() {
			finish()
			bits, gaps = 0, 0
			prev = cc.Acknowledgment{}
			continue
		}
		if prev.Arrival.IsZero() || ack.SSRC != prev.SSRC || ack.Departure.Sub(prev.Departure) > 3*time.Millisecond ||
			ack.Departure.Before(prev.Departure) || ack.Arrival.Before(prev.Arrival) {
			finish()
			first, bits, gaps = ack, 0, 0
		} else {
			bits += (ack.Size + 56) * 8
			if ack.Arrival.Sub(prev.Arrival) >= 250*time.Microsecond {
				gaps++
			}
		}
		prev = ack
	}
	finish()
	if n < 2 {
		return 0
	}
	slices.Sort(samples[:n])
	return samples[n/2]
}

func (g *burstGuard) limit(now time.Time, acks []cc.Acknowledgment, rate, proof int, cleanProof bool) int {
	if g.rate > 0 {
		// Require two clean probes to remove the cap. Silence, a route
		// reset or inactivity must never pin a future connection.
		if proof > 0 {
			if cleanProof && proof > g.rate*5/4 {
				g.confirmations++
			} else {
				g.confirmations = 0
				g.until = now.Add(3 * time.Second)
			}
		}
		if now.Before(g.until) && g.confirmations < 2 {
			return min(rate, g.rate)
		}
		*g = burstGuard{}
	}
	if rate < 3_000_000 {
		return rate
	}
	sample := stretchedMediaRate(acks, rate)
	if sample == 0 {
		return rate
	}
	if g.candidate > 0 && now.Sub(g.last) <= 350*time.Millisecond && max(sample, g.candidate) <= 2*min(sample, g.candidate) {
		g.rate = max(380_000, (sample+g.candidate)*45/100)
		g.until = now.Add(3 * time.Second)
		return min(rate, g.rate)
	}
	g.last, g.candidate = now, sample
	return rate
}

// Restoring an estimate does not prove that the bottleneck can absorb a
// whole picture at once. Keep pacing through one more guard interval while
// the estimator and encoder can already ramp back up. Do not extend this
// interval on ordinary feedback, or retain it on a new path.
func (r *pathCapacity) paceBursts(now time.Time) bool {
	if r.relay {
		r.paceUntil = time.Time{}
		return false
	}
	if r.guard.rate > 0 {
		r.paceUntil = now.Add(3 * time.Second)
		return true
	}
	return now.Before(r.paceUntil)
}
