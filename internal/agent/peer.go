// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"context"
	"fmt"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/agent/gcc"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/rtc"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/cc"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
)

// reportLatest reads the estimator inside the mailbox lock because callbacks
// can run out of order. The receiver may consume without taking this lock.
func reportLatest(mu *sync.Mutex, reports chan int, current func() int) {
	mu.Lock()
	defer mu.Unlock()
	bitrate := current()
	select {
	case reports <- bitrate:
		return
	default:
	}
	select {
	case <-reports:
	default:
	}
	select {
	case reports <- bitrate:
	default:
	}
}

type peerState struct {
	peer  *webrtc.PeerConnection
	state webrtc.PeerConnectionState
}

func watchPeer(ctx context.Context, pc *webrtc.PeerConnection, states chan<- peerState, reportConnected func()) {
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		if state == webrtc.PeerConnectionStateConnected {
			reportConnected()
		}
		select {
		case states <- peerState{pc, state}:
		case <-ctx.Done():
		}
	})
}

func peerSettings(loopback bool) webrtc.SettingEngine {
	settings := webrtc.SettingEngine{}
	rtc.ConfigureSettings(&settings, loopback, false, hostio.ClipboardWireMax)
	return settings
}

// RestrictToLoopback restricts ICE to IPv4 loopback (see internal/rtc).
func RestrictToLoopback(settings *webrtc.SettingEngine) {
	rtc.RestrictToLoopback(settings)
}

// nackBudgetEstimator wraps the path-capacity estimator so stream setup binds
// into senderPacer and the NACK responder reads the active pacer rate while
// hostSession reports observe the raw path estimate.
type nackBudgetEstimator struct {
	cc.BandwidthEstimator
	pacer *measuredPacer
}

func (e *nackBudgetEstimator) AddStream(info *interceptor.StreamInfo, writer interceptor.RTPWriter) interceptor.RTPWriter {
	e.pacer.bounded.register(info)
	if strings.HasPrefix(strings.ToLower(info.MimeType), "video/") {
		writer = e.pacer.feedback.countWriter(info.SSRC, writer)
	}
	return e.BandwidthEstimator.AddStream(info, writer)
}

func (e *nackBudgetEstimator) GetTargetBitrate() int {
	if e.pacer == nil {
		return e.BandwidthEstimator.GetTargetBitrate()
	}
	return int(e.pacer.rate.Load())
}

func (e *nackBudgetEstimator) rawTargetBitrate() int {
	return e.BandwidthEstimator.GetTargetBitrate()
}

func newSender(loopback, loopbackOnly bool, approved sigproto.Message, profile sigproto.Profile, reports chan int) (*webrtc.PeerConnection, error) {
	engine := &webrtc.MediaEngine{}
	registry := &interceptor.Registry{}
	if err := engine.RegisterDefaultCodecs(); err != nil {
		return nil, err
	}
	if err := hostio.RegisterHEVCColor(engine); err != nil {
		return nil, err
	}
	pacer := newMeasuredPacer(profile.InitialBitrate)
	pacer.setCeiling(profile.MaxBitrate, false)
	fec := newFECSender()
	fec.pacer = pacer.bounded
	closePacer := func() {
		_ = fec.Close()
		_ = pacer.Close()
	}
	history := uint16(4096)
	if profile.MaxBitrate > hostio.DefaultVideoBitrate {
		// At 500 Mbps, 4,096 packets cover less than 80 ms of full-size RTP.
		history = 32768
	}
	if err := configurePacedNACK(engine, registry, pacer.bounded, history); err != nil {
		closePacer()
		return nil, err
	}
	registry.Add(fecSenderFactory{sender: fec})
	congestion, err := cc.NewInterceptor(func() (cc.BandwidthEstimator, error) {
		bwe, err := gcc.NewSendSideBWE(
			gcc.SendSideBWEInitialBitrate(profile.InitialBitrate),
			gcc.SendSideBWEMinBitrate(380_000),
			gcc.SendSideBWEMaxBitrate(bandwidthForVideo(profile.MaxBitrate)),
			gcc.SendSideBWEPacer(pacer),
			gcc.SendSideBWEOnRTT(pacer.noteRTT),
			gcc.SendSideBWEStampTWCC(),
			gcc.SendSideBWEPathCapacity(pacer.capacityLimit),
		)
		if err != nil {
			return nil, err
		}
		pacer.gccStatus = bwe.Status
		pacer.refreshPath = bwe.RefreshPath
		pacer.pathStats = bwe.PathStats
		return &nackBudgetEstimator{BandwidthEstimator: bwe, pacer: pacer}, nil
	})
	if err != nil {
		closePacer()
		return nil, err
	}
	var reportMu sync.Mutex
	congestion.OnNewPeerConnection(func(_ string, estimator cc.BandwidthEstimator) {
		readRaw := estimator.GetTargetBitrate
		if wrapped, ok := estimator.(*nackBudgetEstimator); ok {
			readRaw = wrapped.rawTargetBitrate
		}
		estimator.OnTargetBitrateChange(func(_ int) {
			reportLatest(&reportMu, reports, readRaw)
		})
	})
	registry.Add(congestion)
	if err := configurePacedReports(engine, registry); err != nil {
		closePacer()
		return nil, err
	}
	registry.Add(senderOriginal{})
	settings := peerSettings(loopback)
	rtc.ConfigureRestartChecks(&settings, approved.ICERestart)
	if !loopbackOnly {
		rtc.ConfigureNomination(&settings, approved, approved.Account)
		// Without negotiated restart, Pion otherwise waits two seconds even
		// when a working relay is the only valid pair. Leave restart, display
		// and forced-relay settings unchanged.
		if !approved.ICERestart && !approved.RelayOnly && (approved.Mode == sigproto.ModeControl || approved.Mode == sigproto.ModeView) {
			settings.SetRelayAcceptanceMinWait(150 * time.Millisecond)
		}
	}
	if approved.Handoff {
		rtc.ConfigureHandoff(&settings, approved.RelayOnly)
	}
	if loopbackOnly {
		RestrictToLoopback(&settings)
	}
	rtc.RestrictLAN(&settings, approved)
	pc, err := webrtc.NewAPI(webrtc.WithSettingEngine(settings), webrtc.WithMediaEngine(engine), webrtc.WithInterceptorRegistry(registry)).NewPeerConnection(PeerConfig(approved))
	if err != nil {
		closePacer()
		return nil, err
	}
	pacer.bind(pc)
	fec.bind(pc)
	return pc, nil
}

type rateWindow struct {
	max, used int
	started   time.Time
	interval  time.Duration
}

func (r *rateWindow) allow() bool {
	interval := r.interval
	if interval == 0 {
		interval = time.Second
	}
	if time.Since(r.started) >= interval {
		r.started = time.Now()
		r.used = 0
	}
	if r.used >= r.max {
		return false
	}
	r.used++
	return true
}

func bindChannels(pc *webrtc.PeerConnection, approved sigproto.Message, events *eventWriter, gate *inputGate, active *atomic.Pointer[webrtc.PeerConnection]) (*webrtc.DataChannel, error) {
	display := approved.Mode == sigproto.ModeDisplay
	if approved.Mode != sigproto.ModeControl && !display {
		return nil, nil
	}
	input, err := pc.CreateDataChannel("input-v1", nil)
	if err != nil {
		return nil, err
	}
	keys := rateWindow{max: 200}
	input.OnMessage(func(msg webrtc.DataChannelMessage) {
		observed := gate.observe.Load()
		if observed {
			gate.received.Add(1)
		}
		if !msg.IsString {
			if observed {
				gate.rejected.Add(1)
			}
			return
		}
		generation := gate.generation.Load()
		op, valid := hostio.ParseInput(msg.Data)
		switch {
		case active.Load() != pc || generation&1 != 0 && op.Kind != "release":
			if observed {
				gate.fenced.Add(1)
			}
		case valid && ((!display && (!op.IsMotion() || op.Kind == "move" && (op.MultiScreenEpoch != 0 || op.WindowEpoch != 0))) || (display && op.MultiScreenEpoch == 0 && op.WindowEpoch == 0 && op.ForSecondDisplay())) && (keys.allow() || op.Kind == "release" || op.IsTouchEnd() || (op.Kind == "key" || op.Kind == "click") && !op.Down):
			events.sendPeerInput(Event{Kind: "input", Input: &op}, gate, generation, pc, active)
		default:
			if observed {
				gate.rejected.Add(1)
			}
		}
	})
	input.OnClose(func() { events.releaseClosedPeer(pc, active) })
	if display {
		return nil, nil
	}

	ordered, retries := false, uint16(0)
	motion, err := pc.CreateDataChannel("motion-v1", &webrtc.DataChannelInit{Ordered: &ordered, MaxRetransmits: &retries})
	if err != nil {
		return nil, err
	}
	moves := rateWindow{max: 250}
	motion.OnMessage(func(msg webrtc.DataChannelMessage) {
		observed := gate.observe.Load()
		if observed {
			gate.received.Add(1)
		}
		generation := gate.generation.Load()
		switch {
		case active.Load() != pc || generation&1 != 0:
			if observed {
				gate.fenced.Add(1)
			}
			return
		case msg.IsString && moves.allow():
			if op, valid := hostio.ParseInput(msg.Data); valid && op.IsMotion() {
				events.sendPeerInput(Event{Kind: "input", Input: &op}, gate, generation, pc, active)
				return
			}
		}
		if observed {
			gate.rejected.Add(1)
		}
	})

	if !approved.Clipboard {
		return nil, nil
	}
	clipboard, err := pc.CreateDataChannel("clipboard-v1", nil)
	if err != nil {
		return nil, err
	}
	transfers := rateWindow{max: 8}
	clipboard.OnMessage(func(msg webrtc.DataChannelMessage) {
		if active.Load() != pc {
			return
		}
		if !msg.IsString || !transfers.allow() {
			return
		}
		if clip, valid := hostio.ParseClipboard(msg.Data, false); valid {
			events.sendPeerClipboard(Event{Kind: "clipboard", Clip: &clip}, pc, active, gate)
		}
	})
	return clipboard, nil
}

func PeerConfig(msg sigproto.Message) webrtc.Configuration {
	return rtc.PeerConfig(msg)
}

func Gather(ctx context.Context, pc *webrtc.PeerConnection, description webrtc.SessionDescription) error {
	return rtc.Gather(ctx, pc, description, 8*time.Second)
}

// videoCapability is the RTP codec of the desktop track.
func videoCapability(codec string) webrtc.RTPCodecCapability {
	if hostio.IsHEVCColor(codec) {
		return hostio.HEVCColorRTP(codec).RTPCodecCapability
	}
	if codec == hostio.CodecAV1 {
		return webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeAV1, ClockRate: 90000}
	}
	if codec == hostio.CodecH265 {
		return webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH265, ClockRate: 90000}
	}
	return webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"}
}

func addTrack(pc *webrtc.PeerConnection, codec webrtc.RTPCodecCapability, id string) (*webrtc.TrackLocalStaticSample, *webrtc.RTPSender, error) {
	track, err := webrtc.NewTrackLocalStaticSample(codec, id, "open-remote")
	if err != nil {
		return nil, nil, err
	}
	xc, err := pc.AddTransceiverFromTrack(track, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})
	if err != nil {
		return nil, nil, err
	}
	if hostio.MultiScreenSlot(id) != 0 || hostio.WindowSlot(id) != 0 {
		// Auxiliary screen and window tracks negotiate H.265 (when offered) +
		// H.264 fallback with RTX only, keeping per-slot SDP compact while
		// supporting unified session codec selection and live H.265 <-> H.264 switching.
		codecs := xc.Sender().GetParameters().Codecs
		h264Cap := videoCapability(hostio.CodecH264)
		var preferences []webrtc.RTPCodecParameters
		addWithRTX := func(match webrtc.RTPCodecParameters) {
			preferences = append(preferences, match)
			apt := fmt.Sprintf("apt=%d", match.PayloadType)
			for _, rtx := range codecs {
				if rtx.MimeType == "video/rtx" && rtx.SDPFmtpLine == apt {
					preferences = append(preferences, rtx)
					break
				}
			}
		}
		if codec.MimeType == webrtc.MimeTypeH265 {
			for _, c := range codecs {
				if c.MimeType == webrtc.MimeTypeH265 && c.SDPFmtpLine == "" {
					addWithRTX(c)
					break
				}
			}
		}
		for _, c := range codecs {
			if c.MimeType == h264Cap.MimeType && c.SDPFmtpLine == h264Cap.SDPFmtpLine {
				addWithRTX(c)
				break
			}
		}
		if len(preferences) > 0 {
			if err := xc.SetCodecPreferences(preferences); err != nil {
				return nil, nil, err
			}
		}
	}
	if codec.MimeType == webrtc.MimeTypeH265 {
		name := hostio.HEVCCodecFromFMTP(codec.SDPFmtpLine)
		if hostio.IsHEVCColor(name) {
			if err := xc.SetCodecPreferences(hostio.HEVCColorRTPWithRTX(name)); err != nil {
				return nil, nil, err
			}
		}
	}
	return track, xc.Sender(), nil
}

// Receiver-reported video loss per peer, in permille (last report).
var peerLosses sync.Map // map[*webrtc.PeerConnection]*atomic.Int32

func setPeerLoss(pc *webrtc.PeerConnection, permille int) {
	value, _ := peerLosses.LoadOrStore(pc, new(atomic.Int32))
	value.(*atomic.Int32).Store(int32(permille))
}

func peerLoss(pc *webrtc.PeerConnection) int {
	if pc == nil {
		return 0
	}
	if value, ok := peerLosses.Load(pc); ok {
		return int(value.(*atomic.Int32).Load())
	}
	return 0
}

// videoLossReport returns the loss from a receiver report for this sender's
// stream, or ok=false when the stream carried nothing since the previous
// report. Several video senders share a PeerConnection (one per prepared
// codec) and the viewer reports every negotiated stream each second, so
// without this the idle ones' constant 0 overwrites the active stream's loss.
func videoLossReport(report rtcp.ReceptionReport, lastSequence *uint32) (permille int, ok bool) {
	if report.LastSequenceNumber == *lastSequence {
		return 0, false
	}
	*lastSequence = report.LastSequenceNumber
	return int(report.FractionLost) * 1000 / 256, true
}

func readVideoFeedback(ctx context.Context, sender *webrtc.RTPSender, events *eventWriter, pc *webrtc.PeerConnection, active *atomic.Pointer[webrtc.PeerConnection]) {
	var last time.Time
	var lastSequence uint32 // an idle stream reports 0 forever
	for ctx.Err() == nil {
		packets, _, err := sender.ReadRTCP()
		if err != nil {
			return
		}
		var feedback *videoFeedback
		if entry, ok := senderPacers.Load(pc); ok {
			feedback = &entry.(*measuredPacer).feedback
		}
		for _, packet := range packets {
			switch p := packet.(type) {
			case *rtcp.TransportLayerNack:
				if feedback != nil {
					feedback.nack.Add(1)
				}
			case *rtcp.ReceiverReport:
				for _, report := range p.Reports {
					if report.SSRC == uint32(sender.GetParameters().Encodings[0].SSRC) {
						if permille, ok := videoLossReport(report, &lastSequence); ok {
							setPeerLoss(pc, permille)
							if feedback != nil {
								// RFC 3550 cumulative loss is signed 24-bit. Negative means duplicates.
								lost := report.TotalLost
								if lost >= 1<<23 {
									lost = 0
								}
								feedback.lost.Store(lost)
							}
						}
					}
				}
			case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
				if feedback != nil {
					if _, ok := packet.(*rtcp.PictureLossIndication); ok {
						feedback.pli.Add(1)
					} else {
						feedback.fir.Add(1)
					}
				}
				pacer := boundedSender(pc)
				if active.Load() == pc && (pacer != nil && pacer.allowKey(time.Now()) || pacer == nil && time.Since(last) > time.Second/2) {
					if feedback != nil {
						feedback.keyRequests.Add(1)
					}
					last = time.Now()
					events.sendPeerEvent(pacer.keyframeEvent(), pc, active)
				}
			}
		}
	}
}

func route(pc *webrtc.PeerConnection) string {
	name, _ := routeInfo(pc)
	return name
}

func localCandidate(c *webrtc.ICECandidate) bool {
	if c == nil || c.Typ != webrtc.ICECandidateTypeHost {
		return false
	}
	ip, err := netip.ParseAddr(c.Address)
	return err == nil && (ip.Unmap().IsPrivate() || ip.IsLinkLocalUnicast())
}

func routeInfo(pc *webrtc.PeerConnection) (string, bool) {
	pair, err := pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
	if err != nil || pair == nil {
		return "unknown", false
	}
	if pair.Local.Typ == webrtc.ICECandidateTypeRelay || pair.Remote.Typ == webrtc.ICECandidateTypeRelay {
		return "relay", false
	}
	return "direct", localCandidate(pair.Local) && localCandidate(pair.Remote)
}
