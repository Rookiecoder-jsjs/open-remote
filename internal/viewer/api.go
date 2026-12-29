// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"slices"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/nack"
	"github.com/pion/webrtc/v4"
)

// nackMaxPerPacket bounds how often one sequence number is NACKed. Pion
// hands a repaired (RTX) packet to the track without passing it through the
// media stream's NACK generator, so the generator never learns the gap was
// filled: its last-consecutive mark sticks at the first loss for a whole
// receive log (maxHighRateReorder packets, ~10 s at 15 Mbps) and every
// nackInterval it would NACK every packet missed since, repaired or not.
// The host's responder caps retransmissions at GCC's target (about 1 Mbps
// once loss has cut it), works through each NACK oldest first and stops at
// the cap, so without this bound the budget goes to packets the viewer
// already has and fresh gaps are never repaired.
const nackMaxPerPacket = 3

func isNACK(f interceptor.RTCPFeedback) bool { return f.Type == "nack" && f.Parameter == "" }

var (
	tickNACK    bool
	lateRepairs = tickNACK
)

// newAPI is pion's default API (codecs, NACK, RTCP reports, TWCC feedback
// for the host's bandwidth estimate) except that receiveVideoFrames asks for
// missing packets itself (see gapNACK). Pion's generator only stays for its
// SDP feedback lines.
func newAPI(settings webrtc.SettingEngine) *webrtc.API {
	// Use the same MTU for Pion and the per-track video read buffers.
	settings.SetReceiveMTU(videoReceiveMTU)
	engine := &webrtc.MediaEngine{}
	registry := &interceptor.Registry{}
	if engine.RegisterDefaultCodecs() != nil || hostio.RegisterHEVCColor(engine) != nil || webrtc.RegisterDefaultInterceptorsWithOptions(engine, registry,
		webrtc.WithNackGeneratorOptions(nack.GeneratorInterval(nackInterval), nack.GeneratorSize(maxHighRateReorder), nack.GeneratorMaxNacksPerPacket(nackMaxPerPacket),
			nack.GeneratorStreamsFilter(func(info *interceptor.StreamInfo) bool {
				return tickNACK && slices.ContainsFunc(info.RTCPFeedback, isNACK)
			}))) != nil {
		return webrtc.NewAPI(webrtc.WithSettingEngine(settings))
	}
	registry.Add(repairTapFactory{})
	return webrtc.NewAPI(webrtc.WithSettingEngine(settings), webrtc.WithMediaEngine(engine), webrtc.WithInterceptorRegistry(registry))
}
