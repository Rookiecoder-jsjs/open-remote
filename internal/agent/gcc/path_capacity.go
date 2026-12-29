// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package gcc

import (
	"time"

	"github.com/pepedd864/open-remote/internal/agent/gcc/internal/cc"
)

// PathStart is a conservative starting point, never a capacity claim.
const PathStart = 900_000

// SendSideBWEPathCapacity selects the same verified TWCC estimator for
// any selected pair. A nil option leaves the isolated GCC replay alone.
func SendSideBWEPathCapacity(limit func() int) Option {
	return func(e *SendSideBWE) error { e.pathLimit = limit; return nil }
}

// Statistics travel only on the opt-in stream health channel. Keep cumulative
// counters so a skipped health snapshot does not hide a backoff.
// PathReport separates permission for clean direct bursts from evidence
// of congestion. Random loss alone grants neither.
type PathReport struct {
	BurstLimited                                   bool
	Media, Clean, Pressure, Rising, ProbeConfirmed bool
	AckBps, LossBP                                 int
}

type pathStats struct {
	pressure, rising, confirmed                                                                 bool
	media, clean                                                                                bool
	ackBytes, ackBps, mediaRaises                                                               int
	reports, acks, loss, trials, proofs, proof, raises, probeCuts, lossCuts, delayCuts, expired int
	rtt, forward                                                                                time.Duration
}

// Bound delivery by both packet clocks and elapsed feedback time. One
// compressed train or a single key picture cannot establish a new rate.
type deliveryWindow struct {
	at    time.Time
	end   cc.Acknowledgment
	bytes int
}

func (w *deliveryWindow) sample(now time.Time, end cc.Acknowledgment, total int) int {
	start := *w
	if !start.at.IsZero() && now.Sub(start.at) < 200*time.Millisecond {
		return 0
	}
	*w = deliveryWindow{now, end, total}
	if start.at.IsZero() || now.Sub(start.at) > 500*time.Millisecond {
		return 0
	}
	sent, received := end.Departure.Sub(start.end.Departure), end.Arrival.Sub(start.end.Arrival)
	if min(sent, received) < 100*time.Millisecond {
		return 0
	}
	span := max(now.Sub(start.at), sent, received)
	return int(int64(total-start.bytes) * 8 * int64(time.Second) / int64(span))
}

type pathCapacity struct {
	evidence     pathEvidence
	dropBound    bool // require a fresh bandwidth proof before optimistic media raises
	guard        burstGuard
	paceUntil    time.Time
	recovering   bool
	relay        bool
	delivery     deliveryWindow
	lossDelivery deliveryWindow
	lossBP       int // EWMA in basis points
	lossValid    bool
	delivered    int
	deliveredAt  time.Time
	// TWCC arrival and local departure use different epochs. Subtract
	// intervals between matching pairs, never the two clocks directly.
	anchor                                    cc.Acknowledgment
	pressureSince                             time.Time
	slowTrial                                 bool
	stats                                     pathStats
	satisfied                                 bool // intentionally not probing because the desired rung fits
	rate                                      int
	base                                      time.Duration
	lastCut, lastProof, lastDecay, started, lastFeedback time.Time
	first, last                               cc.Acknowledgment
	probeLastDep                              time.Time
	bits, packets, probeSent, probeLost       int
	invalid, used                             bool
}

// A path change can add a fixed propagation delay in both directions.
// Keep the initial backoff. Do not treat a stable offset as fresh queue
// growth on every report. This never grants a probe or clean-path credit.
type pathEvidence struct {
	step, previous                         time.Duration
	since, last, window                    time.Time
	near, corroborated, deliveredAt        time.Time
	verified, resumeUntil                  time.Time
	packets, lost                          int
	severe, recentDelivery, sparseDelivery bool
	calibrated                             bool // a full media window previously confirmed this offset
}

// A brief TWCC gap invalidates throughput, not necessarily propagation
// delay. The gap can precede the step or interrupt its initial validation.
// Retain only the timing hypothesis. Grace requires pre-gap verification,
// and a second gap cannot extend it without fresh media delivery.
func (s *pathEvidence) resume(now time.Time, forward time.Duration, media bool) {
	old := *s
	*s = pathEvidence{}
	if !media || old.severe || old.last.IsZero() || now.Sub(old.last) >= 1500*time.Millisecond {
		return
	}
	if old.step == 0 {
		// The first shifted packet may itself arrive in a late report.
		// Keep the previous observation, never substitute a zero baseline.
		s.last, s.previous = old.last, old.previous
		return
	}
	if (forward-old.step).Abs() > 5*time.Millisecond || now.Sub(old.near) >= 1500*time.Millisecond {
		return
	}
	s.step, s.since, s.calibrated = old.step, old.since, old.calibrated
	if old.verified.IsZero() || now.Sub(old.verified) >= 1500*time.Millisecond {
		return
	}
	s.resumeUntil = now.Add(350 * time.Millisecond)
	if expires := old.verified.Add(1500 * time.Millisecond); expires.Before(s.resumeUntil) {
		s.resumeUntil = expires
	}
}

func (s *pathEvidence) observe(now time.Time, forward time.Duration, packets, lost int, direct bool) {
	if !direct {
		*s = pathEvidence{}
		return
	}
	if packets == 0 {
		return
	}
	if now.Sub(s.last) > 300*time.Millisecond {
		s.resume(now, forward, packets > lost)
	}
	if now.Sub(s.window) > 500*time.Millisecond {
		s.window, s.packets, s.lost = now, 0, 0
		s.severe, s.recentDelivery, s.sparseDelivery = false, false, false
	}
	recent := !s.last.IsZero()
	s.last = now
	s.packets += packets
	s.lost += lost
	if packets == lost {
		return
	}
	// Only a step from the baseline qualifies. A slowly growing queue
	// followed by a plateau is still congestion. The original offset is
	// retained so small, successive increases cannot hide a growing queue.
	if recent && s.previous < 10*time.Millisecond && forward >= 18*time.Millisecond && forward <= 80*time.Millisecond {
		s.step, s.since = forward, now
	}
	// Compare the lower edge of the new plateau with the original step.
	// One late feedback batch is common on Wi-Fi. Continued growth, even
	// slow growth, must stop the hold without ratcheting its reference up.
	if s.step > 0 {
		if forward < s.step && (now.Sub(s.since) < 250*time.Millisecond ||
			s.calibrated && forward >= 18*time.Millisecond && s.step-forward <= 5*time.Millisecond) {
			s.step = forward
		}
		if (forward - s.step).Abs() <= 5*time.Millisecond {
			s.near = now
		}
		left := forward < 15*time.Millisecond || forward < s.step-5*time.Millisecond
		if left || now.Sub(s.near) > 150*time.Millisecond {
			// A real queue above a proven propagation step must cost
			// bandwidth immediately. Remember only the old delay, never
			// its delivery or hold credit, in case the queue drains.
			s.corroborated, s.deliveredAt = time.Time{}, time.Time{}
			s.verified, s.resumeUntil = time.Time{}, time.Time{}
			if left || !s.calibrated || s.severe || now.Sub(s.near) >= 1500*time.Millisecond {
				s.step, s.since = 0, time.Time{}
				s.calibrated = false
			}
		}
	}
	s.previous = forward
}

func (s *pathEvidence) stable(now, lastCut time.Time, extraRTT time.Duration, delivered, rate int) bool {
	if s.step == 0 || now.Sub(s.near) > 150*time.Millisecond || extraRTT < 2*s.step-max(8*time.Millisecond, s.step/2) {
		return false
	}
	// The receiver can wait for a timer before returning TWCC. A slow
	// report alone neither confirms nor immediately revokes the RTT change.
	if extraRTT <= 2*s.step+max(40*time.Millisecond, s.step) {
		s.corroborated = now
	}
	// A quiet desktop may offer only a few small packets. A fresh
	// window with low loss can maintain an established propagation delay
	// when both clocks still agree. It cannot establish one or grant a raise.
	quiet := s.calibrated && s.sparseDelivery && s.near.Equal(now) && s.corroborated.Equal(now)
	if delivered > 0 && (quiet || delivered >= rate/2 || s.recentDelivery && delivered >= min(rate/3, 1_000_000)) {
		s.deliveredAt = now
	}
	if !lastCut.After(s.since) || now.Sub(s.since) < 350*time.Millisecond ||
		now.Sub(s.corroborated) > 300*time.Millisecond {
		return false
	}
	if now.Sub(s.deliveredAt) <= 500*time.Millisecond {
		s.calibrated = true
		s.verified = s.deliveredAt
		s.resumeUntil = time.Time{}
		return true
	}
	return now.Before(s.resumeUntil) && s.near.Equal(now)
}

// A drop-only bottleneck need not inflate RTT. Count actual media packets,
// not probe losses or the number of reports. Never infer a cap from a single
// large picture or a sparse control/idle window.
func (s *pathEvidence) limited(now time.Time, delivered, rate int) bool {
	s.window = now
	s.sparseDelivery = s.packets >= 2 && s.lost*100 <= 22*s.packets
	s.recentDelivery = s.packets >= 32 && s.sparseDelivery
	bad := s.packets >= 32 && s.lost*3 >= s.packets && delivered < rate*2/3
	confirmed := s.severe && bad
	s.severe = bad
	if bad {
		s.calibrated = false
	}
	s.packets, s.lost = 0, 0
	return confirmed
}

func (r *pathCapacity) markProof(now time.Time) {
	r.lastProof = now
	r.lastDecay = time.Time{}
}

func (r *pathCapacity) update(now time.Time, rtt time.Duration, acks []cc.Acknowledgment, limit int) int {
	if r.rate == 0 {
		r.rate = min(PathStart, limit)
	} else if !r.lastFeedback.IsZero() && now.Sub(r.lastFeedback) > 2*time.Second {
		if r.relay || !(r.satisfied || !r.lastProof.IsZero()) || now.Sub(r.lastFeedback) > 10*time.Second {
			r.expire(min(r.rate, PathStart, limit))
		} else {
			// A brief static desktop pause on a satisfied direct path leaves
			// no feedback to receive; reset timing anchors without discarding
			// verified capacity.
			r.anchor = cc.Acknowledgment{}
			r.pressureSince = time.Time{}
			r.delivery, r.lossDelivery, r.delivered = deliveryWindow{}, deliveryWindow{}, 0
			r.lossValid = false
		}
	}
	if r.started.IsZero() {
		r.started = now
	}
	if now.Sub(r.lastFeedback) > 300*time.Millisecond {
		// observe checks the media gap separately, including probe-only intervals.
		r.lossDelivery, r.delivered = deliveryWindow{}, 0
		r.lossValid = false
		r.delivery = deliveryWindow{}
		r.stats.ackBps = 0
	}
	r.lastFeedback = now
	// A TWCC report has no feedback-send timestamp. Its apparent RTT
	// includes however long the last packet waited for the receiver timer.
	// Track it for diagnostics, but use the lowest forward transit change
	// among this report's media packets for the standing queue.
	r.stats.reports++
	validRTT := rtt > 0 && rtt < 10*time.Second
	r.stats.rtt = 0
	if validRTT {
		r.stats.rtt = rtt
	}
	previousDelay, previousCuts := r.stats.forward, r.stats.probeCuts
	var transit time.Duration
	var first, last, fastest cc.Acknowledgment
	bits := 0
	media := false
	for _, ack := range acks {
		if !ack.Probe && !ack.Arrival.IsZero() {
			r.stats.ackBytes += ack.Size + 56
			if r.anchor.Departure.IsZero() {
				r.anchor = ack
			}
			dt := ack.Arrival.Sub(r.anchor.Arrival) - ack.Departure.Sub(r.anchor.Departure)
			if !media || dt < transit {
				transit, fastest = dt, ack
			}
			if !media {
				first = ack
			} else {
				bits += (ack.Size + 56) * 8
			}
			last = ack
			media = true
		}
	}
	if media && validRTT && (r.base == 0 || rtt < r.base) {
		r.base = rtt
	}
	if media {
		// Rebase on a new minimum or refresh a quiet anchor periodically
		// so slow clock drift cannot accumulate into a standing queue.
		if transit < 0 || transit < 5*time.Millisecond && fastest.Departure.Sub(r.anchor.Departure) >= 30*time.Second {
			r.anchor = fastest
			transit = 0
		}
		r.stats.forward = transit
	}
	lost, proof := 0, 0
	mediaLost, mediaPackets := 0, 0
	var stretched bool
	for _, ack := range acks {
		if ack.Arrival.IsZero() {
			lost++
		}
		if !ack.Probe {
			mediaPackets++
			if ack.Arrival.IsZero() {
				mediaLost++
			}
			continue
		}
		if r.probeSent == 0 || ack.Departure.Sub(r.probeLastDep) > 80*time.Millisecond {
			r.stats.trials++
			r.probeSent, r.probeLost, r.packets, r.bits = 1, 0, 0, 0
			r.probeLastDep = ack.Departure
			r.first, r.last = cc.Acknowledgment{}, cc.Acknowledgment{}
			r.invalid, r.used = false, false
			if ack.Arrival.IsZero() {
				r.probeLost = 1
				if r.relay {
					r.invalid = true
				}
			} else {
				r.first, r.last, r.packets = ack, ack, 1
			}
			continue
		}
		if ack.Departure.Before(r.probeLastDep) {
			r.invalid = true
		}
		r.probeLastDep = ack.Departure
		r.probeSent++
		if ack.Arrival.IsZero() {
			r.probeLost++
			if r.relay || r.probeLost*3 > r.probeSent {
				r.invalid = true
			}
			continue
		}
		if r.packets == 0 {
			r.first, r.last, r.packets = ack, ack, 1
			continue
		}
		if ack.Arrival.Before(r.last.Arrival) {
			r.invalid = true
		}
		r.last = ack
		r.packets++
		// TWCC accounts for the serialized RTP header. Add the transport
		// allowance used by the sender, minus the TWCC extension already counted.
		r.bits += (ack.Size + 56) * 8
		depSpan := ack.Departure.Sub(r.first.Departure)
		arrSpan := ack.Arrival.Sub(r.first.Arrival)
		span := max(depSpan, arrSpan)
		minPackets := 8
		if !r.relay && r.probeLost > 0 {
			minPackets = 6
		}
		if !r.invalid && !r.used && r.packets >= minPackets && span >= 4*time.Millisecond {
			proof = int(time.Duration(r.bits) * time.Second / span)
			stretchLimit := depSpan * 11 / 10
			if r.relay {
				// Allow a small jitter/TWCC quantization cushion on internet TURN hops.
				stretchLimit += time.Millisecond
			}
			stretched = arrSpan > stretchLimit
		}
	}
	r.stats.acks += len(acks) - lost
	r.stats.loss += lost
	if media && transit > max(18*time.Millisecond, r.base/4) {
		if r.pressureSince.IsZero() {
			r.pressureSince = now
		}
	} else {
		r.pressureSince = time.Time{}
	}
	queued := !r.pressureSince.IsZero() && now.Sub(r.pressureSince) >= 100*time.Millisecond
	// Smooth only media losses. Missing probe padding must not reduce
	// the media budget. Decay on received reports, never on idle time.
	if mediaPackets > 0 {
		sample := mediaLost * 10000 / mediaPackets
		if !r.lossValid {
			r.lossBP = sample
			r.lossValid = true
		} else {
			r.lossBP = (4*r.lossBP + sample + 2) / 5
			// Rounding leaves 1 and 2 bp as fixed points even on a
			// perfectly clean path. Never round away an actual loss.
			if mediaLost == 0 && r.lossBP <= 2 {
				r.lossBP = 0
			}
		}
	} else if lost == 0 && proof > 0 && !r.invalid && !stretched && !queued && r.lossBP > 0 {
		// Clean, unstretched padding trains on a quiet link decay stale media
		// loss so a relay cannot deadlock at the 380 kbps floor when media stops.
		r.lossBP = (3 * r.lossBP) / 5
	}
	growing := media && validRTT && transit > 5*time.Millisecond && transit > previousDelay+2*time.Millisecond
	rising := growing && transit > max(18*time.Millisecond, r.base/4)
	hold := r.lossBP >= 200
	lossPressure := r.lossBP > 1000 && (growing || mediaPackets >= 4 && !media) || r.relay && (mediaPackets > 0 || lost > 0) && r.lossBP >= 500
	// A compressed click burst is not proof. Require a complete delivery
	// window on both clocks before using 85% of its actual goodput.
	r.evidence.observe(now, transit, mediaPackets, mediaLost, !r.relay && validRTT)
	limited := false
	if !media || !validRTT {
		r.lossDelivery, r.delivered = deliveryWindow{}, 0
	} else if bps := r.lossDelivery.sample(now, last, r.stats.ackBytes); bps > 0 {
		r.delivered, r.deliveredAt = bps, now
		limited = !r.relay && r.evidence.limited(now, bps, r.rate)
		if limited {
			lossPressure = true
		}
		if !r.relay && !queued && !growing && !limited {
			r.markProof(now)
		}
	}
	floor := 0
	if !r.relay && now.Sub(r.deliveredAt) <= 300*time.Millisecond {
		floor = min(limit, r.delivered*85/100)
	}
	freshDelivery := r.delivered
	if now.Sub(r.deliveredAt) > 300*time.Millisecond {
		freshDelivery = 0
	}
	if media && validRTT && !r.relay && !limited && !r.evidence.severe && r.lossBP <= 2500 &&
		transit <= r.evidence.step+15*time.Millisecond && r.evidence.stable(now, r.lastCut, rtt-r.base, freshDelivery, r.rate) {
		// Bounded jitter on a corroborated step is not new forward
		// pressure. Keep the raw offset for clean-path and probe gating.
		queued, rising, lossPressure = false, false, false
	}
	r.stats.rising, r.stats.confirmed = rising, false
	r.stats.pressure = queued || rising || lossPressure
	proofWindow := 1500 * time.Millisecond
	if r.recovering {
		proofWindow = 4000 * time.Millisecond
	} // leave time for the 2 s recovery probe plus credit save and RTT
	span := max(last.Departure.Sub(first.Departure), last.Arrival.Sub(first.Arrival))
	if !r.stats.pressure && span >= 20*time.Millisecond && time.Duration(bits)*time.Second/span >= time.Duration(r.rate/2) {
		r.markProof(now)
	}
	cleanProbe := lost == 0 && !hold
	randomLossProbe := !r.relay && r.lossBP <= 2500 && !stretched && proof >= r.rate*3/4 && r.pressureSince.IsZero() && !queued
	if queued || lossPressure {
		r.invalid, r.slowTrial = true, false
		if now.Sub(r.lastCut) >= 250*time.Millisecond && r.rate > floor {
			if limited {
				r.dropBound = true
				r.rate = min(r.rate, r.delivered)
				r.stats.lossCuts++
			} else if lossPressure {
				r.rate = int(int64(r.rate) * int64(20000-r.lossBP) / 20000)
				r.stats.lossCuts++
			} else {
				r.rate = r.rate * 3 / 4
				if transit > 100*time.Millisecond {
					r.rate /= 2
				}
				r.stats.delayCuts++
			}
			r.lastCut = now
		}
	} else if proof > 0 && !r.invalid && validRTT && !growing && now.Sub(r.lastCut) >= 400*time.Millisecond && (cleanProbe || randomLossProbe) {
		r.used = true
		r.markProof(now)
		r.stats.proofs++
		r.stats.proof = proof
		confirmedProof := proof >= r.rate
		if r.recovering && r.rate < 2_500_000 {
			// Below 2.5 Mbps, require measurable headroom so a 2.4 Mbps capped relay
			// cannot confirm an upgrade within the +1 ms jitter cushion. Above 2.5 Mbps,
			// an unstretched clean proof near an internet TURN ceiling (~3.7 Mbps)
			// confirms without having to overshoot the policer.
			confirmedProof = proof >= r.rate*105/100
		}
		r.stats.confirmed = cleanProbe && !stretched && confirmedProof && r.pressureSince.IsZero() && (!media || transit <= previousDelay+2*time.Millisecond)
		// Media can preempt padding in the middle of a trial. A low send
		// rate is not a capacity ceiling. Require repeated receiver-side
		// stretching before lowering an established estimate on dispersion.
		keep := 95
		if r.recovering && !stretched {
			keep = 98
		}
		next := min(r.rate*3/2, proof*keep/100, limit)
		slow := cleanProbe && stretched && next < r.rate
		if next > r.rate {
			if r.stats.confirmed {
				r.dropBound = false
			}
			r.stats.raises++
			r.rate = next
		} else if slow && r.slowTrial {
			r.stats.probeCuts++
			r.rate = next
		}
		r.slowTrial = slow
	} else if !r.satisfied && now.Sub(r.started) > 1500*time.Millisecond && now.Sub(r.lastProof) > proofWindow && r.rate > PathStart {
		if !r.relay && !r.lastProof.IsZero() {
			// Direct path with previously verified capacity: never slam back to
			// PathStart (900 kbps) on sparse traffic or a single delay blip.
			// Decay gently while quiet; real congestion cuts via delayCuts/lossCuts.
			if r.pressureSince.IsZero() && !r.stats.pressure && (r.lastDecay.IsZero() || now.Sub(r.lastDecay) >= time.Second) {
				r.rate = max(PathStart, r.rate*95/100)
				r.lastDecay = now
			}
		} else {
			// Sparse ACKs alone cannot renew an unproven or relay capacity measurement.
			r.rate = PathStart
			r.stats.expired++
		}
	}
	if floor > r.rate {
		r.rate = floor
		r.markProof(now)
	}
	// Use the same evidence to admit direct frames and to learn from
	// ordinary delivery after active probing has stopped.
	r.stats.media = media
	r.stats.pressure = r.stats.pressure || r.stats.probeCuts != previousCuts
	transitRising := media && transit > 5*time.Millisecond && transit > previousDelay+2*time.Millisecond
	r.stats.clean = lost == 0 && !hold && !queued && r.stats.probeCuts == previousCuts &&
		(!media || !transitRising && r.pressureSince.IsZero())
	if !r.stats.clean {
		r.delivery = deliveryWindow{}
		r.stats.ackBps = 0
	} else if media {
		if bps := r.delivery.sample(now, last, r.stats.ackBytes); bps > 0 {
			r.stats.ackBps = bps
			if floor := min(limit, bps*3/2); !r.relay && !r.dropBound && floor > r.rate {
				r.rate = floor
				r.stats.mediaRaises++
				r.markProof(now)
			}
		}
	}
	if !r.relay {
		before := r.guard.rate
		r.rate = r.guard.limit(now, acks, r.rate, proof, cleanProbe && !stretched && !r.invalid && !r.stats.pressure)
		if before == 0 && r.guard.rate > 0 {
			r.stats.pressure = true
		}
	}
	r.rate = min(limit, max(380000, r.rate))
	return r.rate
}

func (r *pathCapacity) expire(next int) {
	if !r.lastFeedback.IsZero() {
		r.stats.expired++
	}
	r.stats.rtt, r.stats.forward = 0, 0
	r.stats.media, r.stats.clean, r.stats.ackBps = false, false, 0
	*r = pathCapacity{rate: next, stats: r.stats, relay: r.relay}
}

// PathStats is sampled with the sender health message, never per packet.
func (e *SendSideBWE) PathStats() map[string]int {
	e.lock.Lock()
	defer e.lock.Unlock()
	r := &e.capacity
	s := r.stats
	return map[string]int{
		"ackBytes": s.ackBytes, "ackBps": s.ackBps, "mediaRaises": s.mediaRaises,
		"reports": s.reports, "received": s.acks, "lost": s.loss,
		"rttUs": int(s.rtt.Microseconds()), "baseUs": int(r.base.Microseconds()),
		"forwardUs": int(s.forward.Microseconds()),
		"trials":    s.trials, "proofs": s.proofs, "proofBps": s.proof, "raises": s.raises,
		"lossBasisPoints": e.capacity.lossBP, "lossCuts": s.lossCuts, "delayCuts": s.delayCuts, "probeCuts": s.probeCuts, "expired": s.expired,
	}
}

// Run on every TWCC report, including when delay-based GCC is holding.
// The scheduler and encoder see the same committed estimate.
func (e *SendSideBWE) updateCapacity(now time.Time, rtt time.Duration, acks []cc.Acknowledgment) {
	e.lock.Lock()
	defer e.lock.Unlock()
	limit := e.maxBitrate
	if e.pathLimit != nil {
		limit = e.pathLimit()
		if limit == 0 {
			e.capacity = pathCapacity{}
			return
		}
	}
	if !e.pathSince.IsZero() {
		// A late report for the previous ICE pair is not a path measurement.
		for len(acks) > 0 && acks[0].Departure.Before(e.pathSince) {
			acks = acks[1:]
		}
	}
	if len(acks) == 0 {
		return
	}
	if e.capacity.rate == 0 {
		e.capacity.rate = min(e.latestBitrate, PathStart, limit)
	}
	if p, ok := e.pacer.(interface{ NeedsProbe() bool }); ok {
		e.capacity.satisfied = !p.NeedsProbe()
	}
	if p, ok := e.pacer.(interface{ RelayLimited() bool }); ok {
		e.capacity.relay = p.RelayLimited()
	}
	if p, ok := e.pacer.(interface{ RelayPath() bool }); ok {
		e.capacity.relay = e.capacity.relay || p.RelayPath()
	}
	if p, ok := e.pacer.(interface{ RecoveryProbing() bool }); ok {
		e.capacity.recovering = p.RecoveryProbing()
		e.capacity.relay = e.capacity.relay || e.capacity.recovering
	}
	next := e.capacity.update(now, rtt, acks, min(limit, e.maxBitrate))
	if listener, ok := e.pacer.(interface{ OnPathReport(time.Time, PathReport) }); ok {
		st := e.capacity.stats
		listener.OnPathReport(now, PathReport{BurstLimited: e.capacity.paceBursts(now), Media: st.media, Clean: st.clean, Pressure: st.pressure, Rising: st.rising, ProbeConfirmed: st.confirmed, AckBps: st.ackBps, LossBP: e.capacity.lossBP})
	}
	if next != e.latestBitrate {
		e.latestBitrate = next
		e.pacer.SetTargetBitrate(next)
		if e.onTargetBitrateChange != nil {
			go e.onTargetBitrateChange(next)
		}
	}
}

// RefreshPath is called on the session loop, including during feedback
// silence. It never grants new capacity without a TWCC proof.
func (e *SendSideBWE) RefreshPath(now time.Time, reset bool) (int, bool) {
	e.lock.Lock()
	defer e.lock.Unlock()
	limit := e.maxBitrate
	if e.pathLimit != nil {
		limit = min(limit, e.pathLimit())
	}
	if limit <= 0 {
		return e.latestBitrate, false
	}
	last := e.capacity.lastFeedback
	if last.IsZero() {
		last = e.pathSince
	}
	stale := !last.IsZero() && now.Sub(last) > 1500*time.Millisecond
	if stale && !e.capacity.relay && (e.capacity.satisfied || !e.capacity.lastProof.IsZero()) {
		if checker, ok := e.pacer.(interface {
			FeedbackSilent(time.Time, time.Duration) bool
		}); ok {
			stale = checker.FeedbackSilent(now, 1500*time.Millisecond) || now.Sub(last) > 10*time.Second
		}
	}
	if reset || stale {
		if reset {
			e.pathSince = now
			stale = false
		}
		next := min(PathStart, limit)
		if !reset {
			next = min(next, e.latestBitrate)
		}
		if reset {
			e.capacity = pathCapacity{rate: next}
		} else {
			e.capacity.expire(next)
		}
		e.latestBitrate = next
		e.pacer.SetTargetBitrate(next)
	}
	if e.latestBitrate > limit {
		e.latestBitrate = limit
		e.capacity.rate = limit
		e.pacer.SetTargetBitrate(limit)
	}
	return e.latestBitrate, stale
}
func (e *SendSideBWE) Status() (string, bool) {
	e.lock.Lock()
	defer e.lock.Unlock()
	if e.capacity.stats.reports == 0 {
		return "", false
	}
	usage := "normal"
	if e.capacity.stats.pressure {
		usage = "overuse"
	}
	return usage, e.capacity.stats.ackBps*3 < e.latestBitrate*2
}
