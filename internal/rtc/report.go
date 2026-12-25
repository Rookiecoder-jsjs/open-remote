// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package rtc

import (
	"context"
	"net"
	"time"

	"github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

// ReportPath runs only on the host, after the server advertised support.
// Stop before reusing a resident signaling connection for another session.
func ReportPath(ctx context.Context, accepted proto.Message, current func() *webrtc.PeerConnection, send func(proto.Message) error) func() {
	_, stop := StartPathReports(ctx, accepted, current, send)
	return stop
}

// StartPathReports also returns a nonblocking wakeup for hosts that start
// reporting before DTLS connects. Only the reporter goroutine reads stats
// and writes to signaling. The ticker retries if the pair isn't ready yet.
func StartPathReports(ctx context.Context, accepted proto.Message, current func() *webrtc.PeerConnection, send func(proto.Message) error) (wake, stop func()) {
	if !accepted.PathReports {
		return func() {}, func() {}
	}
	ctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	changed := make(chan struct{}, 1)
	wake = func() {
		select {
		case changed <- struct{}{}:
		default:
		}
	}
	go func() {
		defer close(done)
		watch := time.NewTicker(time.Second)
		defer watch.Stop()
		var watched *webrtc.PeerConnection
		last := sample{at: time.Now()}
		retry := false
		for {
			select {
			case <-ctx.Done():
				return
			case <-changed:
				retry = true
			case <-watch.C:
			}
			pc := current()
			if pc == nil || pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
				continue
			}
			if pc != watched {
				s := pc.SCTP()
				if s == nil || s.Transport() == nil || s.Transport().ICETransport() == nil {
					continue
				}
				s.Transport().ICETransport().OnSelectedCandidatePairChange(func(*webrtc.ICECandidatePair) { wake() })
				watched = pc
				retry = true
			}
			due := last.pc == nil || time.Since(last.at) >= 15*time.Second-50*time.Millisecond
			if !due && (!retry || last.path != "relay") {
				continue
			}
			now, ok := readSample(pc)
			if !ok {
				continue
			}
			retry = false
			if !due && now.path == "relay" {
				continue
			}
			r := now.report(last)
			last = now
			if ctx.Err() != nil || send(proto.Message{Kind: "path-report", PathReport: &r}) != nil {
				return
			}
		}
	}()
	return wake, func() { cancel(); <-done }
}

type sample struct {
	at       time.Time
	path     string
	pc       *webrtc.PeerConnection
	up, down uint64
	rtt      int64
}

func readSample(pc *webrtc.PeerConnection) (sample, bool) {
	s := pc.SCTP()
	if s == nil || s.Transport() == nil || s.Transport().ICETransport() == nil {
		return sample{}, false
	}
	ice := s.Transport().ICETransport()
	pair, e := ice.GetSelectedCandidatePair()
	if e != nil || pair == nil || pair.Remote == nil || pair.Local == nil {
		return sample{}, false
	}
	stats, ok := ice.GetSelectedCandidatePairStats()
	if !ok {
		return sample{}, false
	}
	path := "wan"
	if pair.Local.Typ == webrtc.ICECandidateTypeRelay || pair.Remote.Typ == webrtc.ICECandidateTypeRelay {
		path = "relay"
	} else if ip := net.ParseIP(pair.Remote.Address); ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
		path = "lan"
	}
	totals := ice.Stats()
	var rtt int64
	if stats.CurrentRoundTripTime > 0 {
		rtt = max(1, int64(stats.CurrentRoundTripTime*1000+.5))
	}
	return sample{time.Now(), path, pc, totals.BytesSent, totals.BytesReceived, rtt}, true
}
func (s sample) report(prev sample) proto.PathReport {
	up, down := s.up, s.down
	if prev.pc == s.pc && up >= prev.up && down >= prev.down {
		up -= prev.up
		down -= prev.down
	}
	seconds := s.at.Sub(prev.at).Seconds()
	return proto.PathReport{Path: s.path, UpBps: int64(float64(up) * 8 / seconds), DownBps: int64(float64(down) * 8 / seconds), RTT: s.rtt, UpBytes: up, DownBytes: down}
}
