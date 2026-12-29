// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

const minWindowSlotBitrate = 600_000

type windowLane struct {
	slot       uint8
	epoch      uint32
	codec      string
	stream     hostio.WindowStream
	rate       int
	startedAt  time.Time
	last       time.Time
	lastKey    time.Time
	sentBytes  int
	sentFrames int
	captureFPS *float64
	encodeFPS  *float64
	captureMs  float64
	encodeMs   float64
	encoder    string
	capture    string
}

type windowHost struct {
	channel      *webrtc.DataChannel
	requests     chan hostio.WindowMessage
	closed       chan struct{}
	open         chan struct{}
	tracks       [hostio.WindowSlots]*webrtc.TrackLocalStaticSample
	senders      [hostio.WindowSlots]*webrtc.RTPSender
	slotCodec    [hostio.WindowSlots]string
	slotBound    [hostio.WindowSlots]bool
	codec        string
	supportsH265 bool
	v2           bool
	mainPaused   bool
	maxSlots     int
	sequence     uint32
	lanes        [hostio.WindowSlots]*windowLane
	legacyActive [hostio.MultiScreenSlots + 1]atomic.Bool
	slotActive   [hostio.WindowSlots + 1]atomic.Bool
	catalog      map[uint64]hostio.WindowInfo
	lastRate     time.Time
	reportAt     time.Time
	budget       int
}

// V1 borrows the screen tracks. V2 has independent RTP streams and must
// not invalidate a screen's IDR or queued samples when an app window closes.
func (w *windowHost) senderSlot(slot uint8) uint8 {
	if w.v2 {
		return hostio.MultiScreenSlots + slot
	}
	return slot
}

func (w *windowHost) hasActive() bool {
	for _, lane := range w.lanes {
		if lane != nil {
			return true
		}
	}
	return false
}

func (w *windowHost) activeCount() int {
	n := 0
	for _, lane := range w.lanes {
		if lane != nil {
			n++
		}
	}
	return n
}

func (w *windowHost) activeRateSum() int {
	total := 0
	for _, lane := range w.lanes {
		if lane != nil && !lane.stream.Minimized {
			total += lane.rate
		}
	}
	return total
}

func (w *windowHost) activeInputMap() map[uint64]uint32 {
	var active map[uint64]uint32
	for _, lane := range w.lanes {
		if lane == nil {
			continue
		}
		if active == nil {
			active = make(map[uint64]uint32, hostio.WindowSlots)
		}
		active[lane.stream.WindowID] = lane.epoch
	}
	return active
}

func (s *hostSession) prepareWindowRemote() error {
	if !s.config.WindowRemote ||
		(s.approved.Mode != sigproto.ModeControl && s.approved.Mode != sigproto.ModeView) {
		return nil
	}
	w := &s.windowRemote
	initialCodec := hostio.CodecH264
	if slices.Contains(s.config.Codecs, hostio.CodecH265) {
		initialCodec = hostio.CodecH265
	}
	for i := range w.tracks {
		slot := uint8(i + 1)
		track, sender, err := addTrack(s.pc, videoCapability(initialCodec), hostio.WindowTrack(slot))
		if err != nil {
			return err
		}
		w.tracks[i] = track
		w.senders[i] = sender
		w.slotCodec[i] = initialCodec
		go s.readWindowFeedback(sender, slot, s.pc)
	}
	return nil
}

func (s *hostSession) readWindowFeedback(sender *webrtc.RTPSender, slot uint8, peer *webrtc.PeerConnection) {
	var last time.Time
	for {
		packets, _, err := sender.ReadRTCP()
		if err != nil {
			return
		}
		for _, packet := range packets {
			switch packet.(type) {
			case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
				if s.windowRemote.slotActive[slot].Load() && time.Since(last) >= 500*time.Millisecond {
					last = time.Now()
					s.events.sendPeerEvent(Event{Kind: "window-keyframe", ScreenSlot: slot}, peer, &s.activePeer)
				}
			}
		}
	}
}

func (s *hostSession) selectWindowCodec(answer string) error {
	w := &s.windowRemote
	if !s.config.WindowRemote || w.tracks[0] == nil || !hostio.SupportsWindowRemote(answer) {
		return nil
	}
	w.v2 = hostio.SupportsWindowRemoteV2(answer)
	w.supportsH265 = w.v2 && slices.Contains(s.config.Codecs, hostio.CodecH265) &&
		slices.Contains(hostio.AdvertisedCodecs(answer), hostio.CodecH265)
	want := s.auxiliaryCodec(w.supportsH265)
	w.codec = want
	for i := range w.tracks {
		if w.slotCodec[i] == want {
			continue
		}
		track, err := webrtc.NewTrackLocalStaticSample(videoCapability(want), hostio.WindowTrack(uint8(i+1)), "open-remote")
		if err != nil {
			return err
		}
		if err := w.senders[i].ReplaceTrack(track); err != nil {
			return err
		}
		w.tracks[i] = track
		w.slotCodec[i] = want
	}
	return nil
}

func (s *hostSession) connectWindowRemote(answer string) error {
	w := &s.windowRemote
	if !s.config.WindowRemote || !hostio.SupportsWindowRemote(answer) {
		return nil
	}
	if w.v2 && w.tracks[0] == nil {
		return nil
	}
	if !w.v2 && s.multiScreen.tracks[0] == nil {
		return nil
	}
	dc, err := s.pc.CreateDataChannel(hostio.WindowChannel, nil)
	if err != nil {
		return err
	}
	if w.codec == "" {
		w.codec = hostio.CodecH264
	}
	w.channel = dc
	w.open = make(chan struct{}, 1)
	w.requests = make(chan hostio.WindowMessage, 32)
	w.closed = make(chan struct{}, 1)
	w.catalog = make(map[uint64]hostio.WindowInfo)
	w.maxSlots = s.computeWindowMaxSlots()
	dc.OnMessage(func(data webrtc.DataChannelMessage) {
		var req hostio.WindowMessage
		if !data.IsString || len(data.Data) > 8192 || json.Unmarshal(data.Data, &req) != nil || !req.ValidRequest() {
			return
		}
		select {
		case w.requests <- req:
		case <-s.ctx.Done():
		}
	})
	dc.OnClose(func() {
		select {
		case w.closed <- struct{}{}:
		default:
		}
	})
	dc.OnOpen(func() {
		select {
		case w.open <- struct{}{}:
		case <-s.ctx.Done():
		}
	})
	return nil
}

func (s *hostSession) windowBitrateBudget() (ceiling, budget int) {
	var initial int
	if s.connected {
		ceiling, initial = s.pathBitrate(s.qualityCeiling)
	} else {
		ceiling, initial = min(s.qualityCeiling, s.supportedBitrate()), s.profile.InitialBitrate
		if s.approved.RelayOnly {
			ceiling = min(ceiling, s.relayProfile.MaxBitrate)
			initial = s.relayProfile.InitialBitrate
		}
	}
	if ceiling <= 0 {
		ceiling = 12_000_000
	}
	if s.estimateReceived && s.lastEstimate > 0 {
		budget = videoBitrate(s.lastEstimate, ceiling)
	} else if initial > 0 {
		budget = min(ceiling, max(initial, ceiling/2))
	} else {
		budget = ceiling
	}
	if s.connected {
		if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
			p := entry.(*measuredPacer)
			if pb := p.senderPathVideoBudget(); pb > 0 {
				budget = min(budget, pb)
			}
		}
	}
	if budget <= 0 {
		budget = ceiling
	}
	return ceiling, budget
}

func (s *hostSession) computeWindowMaxSlots() int {
	w := &s.windowRemote
	trackCap := hostio.WindowSlots
	if !w.v2 {
		trackCap = hostio.MultiScreenSlots
	}
	ceiling, budget := s.windowBitrateBudget()
	// Negotiate slot limit from path/profile capacity; only shrink below ceiling
	// once real media traffic has observed sustained congestion.
	capacity := ceiling
	if s.connected && s.sentBytes > 0 {
		if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
			if entry.(*measuredPacer).congested.Load() && budget > 0 {
				capacity = min(capacity, budget)
			}
		}
	}
	bwSlots := max(1, capacity/minWindowSlotBitrate)
	return min(trackCap, max(w.activeCount(), bwSlots))
}

func (s *hostSession) sendWindowChannel(msg hostio.WindowMessage) {
	dc := s.windowRemote.channel
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	if body, err := json.Marshal(msg); err == nil && len(body) <= hostio.WindowMessageLimit {
		_ = dc.SendText(string(body))
	}
}

func (s *hostSession) publishWindowState(problem string) {
	w := &s.windowRemote
	if w.channel == nil || w.channel.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	w.maxSlots = s.computeWindowMaxSlots()
	streams := make([]hostio.WindowStream, 0, hostio.WindowSlots)
	for _, lane := range w.lanes {
		if lane != nil {
			streams = append(streams, lane.stream)
		}
	}
	s.sendWindowChannel(hostio.WindowMessage{
		Kind:       "window-state",
		Available:  true,
		MaxSlots:   w.maxSlots,
		MainPaused: w.mainPaused,
		Codec:      w.codec,
		Streams:    streams,
		Error:      problem,
	})
}

func (s *hostSession) syncWindowInputGate() {
	s.events.setWindowInput(&s.inputState, s.windowRemote.activeInputMap())
}

func (s *hostSession) requestAllWindowKeyframes() {
	for _, lane := range s.windowRemote.lanes {
		if lane != nil && !lane.stream.Minimized {
			s.events.send(Event{Kind: "window-keyframe", ScreenSlot: lane.slot, Epoch: lane.epoch, WindowID: lane.stream.WindowID})
		}
	}
}

func (s *hostSession) setWindowMainPaused(paused bool) {
	w := &s.windowRemote
	if paused && (!w.hasActive() || s.multiScreen.layout.Epoch != 0) {
		paused = false
	}
	if w.mainPaused == paused {
		return
	}
	wasPaused := s.mainVideoPaused() || s.captureFlow.paused
	w.mainPaused = paused
	nowPaused := s.mainVideoPaused() || s.captureFlow.paused
	if paused {
		if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
			pacer.resetVideo(0)
		}
		if !wasPaused && nowPaused {
			s.events.send(Event{Kind: "video-pause"})
		}
	} else {
		if wasPaused && !nowPaused {
			s.events.send(Event{Kind: "video-resume"})
			s.events.send(Event{Kind: "keyframe"})
		}
		s.rateConfirmed = false
	}
	// Rebalance window rates promptly to reflect freed/reclaimed main bandwidth.
	w.lastRate = time.Time{}
	s.rebalanceWindowRates(time.Now(), true)
	s.publishWindowState("")
}

func (s *hostSession) handleWindowRequest(req hostio.WindowMessage) {
	w := &s.windowRemote
	switch req.Kind {
	case "window-list-request":
		s.events.send(Event{Kind: "window-list-request", ID: req.ID, KnownIcons: req.KnownIcons})
	case "window-main-pause":
		s.setWindowMainPaused(req.Paused)
	case "window-open":
		if hostio.IsColorCodec(s.videoCodec) {
			s.sendWindowChannel(hostio.WindowMessage{Kind: "window-error", WindowID: req.WindowID, Error: "真彩或 HDR 模式下暂不支持单窗口远控"})
			return
		}
		for _, existing := range w.lanes {
			if existing != nil && existing.stream.WindowID == req.WindowID {
				if s.approved.Mode == sigproto.ModeControl {
					s.events.send(Event{Kind: "window-focus", ScreenSlot: existing.slot, Epoch: existing.epoch, WindowID: req.WindowID})
				}
				s.publishWindowState("")
				return
			}
		}
		limit := s.computeWindowMaxSlots()
		w.maxSlots = limit
		if w.activeCount() >= limit {
			s.sendWindowChannel(hostio.WindowMessage{
				Kind:     "window-error",
				WindowID: req.WindowID,
				Error:    fmt.Sprintf("当前网络和轨道上限最多同时打开 %d 个独立窗口", limit),
			})
			return
		}
		slot := uint8(0)
		trackCap := hostio.WindowSlots
		if !w.v2 {
			trackCap = hostio.MultiScreenSlots
		}
		for i := 0; i < trackCap; i++ {
			if w.lanes[i] == nil {
				slot = uint8(i + 1)
				break
			}
		}
		if slot == 0 {
			s.sendWindowChannel(hostio.WindowMessage{
				Kind:     "window-error",
				WindowID: req.WindowID,
				Error:    fmt.Sprintf("最多同时打开 %d 个独立窗口", trackCap),
			})
			return
		}
		if !w.v2 && s.multiScreen.layout.Epoch != 0 {
			s.stopMultiScreen("")
		}
		w.sequence++
		if w.sequence == 0 {
			w.sequence++
		}
		epoch := w.sequence
		info := w.catalog[req.WindowID]
		appName := info.AppName
		if appName == "" {
			appName = "Window"
		}
		now := time.Now()
		rate := s.initialWindowBitrate()
		slotCodec := s.auxiliaryCodec(w.supportsH265)
		w.codec = slotCodec
		if w.v2 {
			s.ensureWindowSlotCodec(slot, slotCodec)
		}
		lw, lh := s.streamLimit()
		targetFPS := s.streamFPS()
		lane := &windowLane{
			slot:  slot,
			epoch: epoch,
			codec: slotCodec,
			stream: hostio.WindowStream{
				Slot:      slot,
				Epoch:     epoch,
				WindowID:  req.WindowID,
				PID:       info.PID,
				AppName:   appName,
				Title:     info.Title,
				Width:     info.Width,
				Height:    info.Height,
				Scale:     info.Scale,
				Minimized: info.Minimized,
				State:     "starting",
				Codec:     slotCodec,
			},
			rate:      rate,
			startedAt: now,
		}
		w.lanes[slot-1] = lane
		if !w.v2 {
			w.legacyActive[slot].Store(true)
		}
		w.slotActive[slot].Store(true)
		if w.reportAt.IsZero() {
			w.reportAt = now
		}
		s.syncWindowInputGate()
		// Publish slot+epoch over SCTP before starting native capture so the
		// viewer registers the stream before the first UDP RTP IDR arrives.
		s.publishWindowState("")
		s.events.send(Event{
			Kind:        "window-start",
			ScreenSlot:  slot,
			Epoch:       epoch,
			WindowID:    req.WindowID,
			Bitrate:     rate,
			LimitWidth:  lw,
			LimitHeight: lh,
			FPS:         targetFPS,
			Codec:       slotCodec,
		})
	case "window-close":
		s.closeWindowSlot(req.Slot, req.Epoch, "stopped", false)
	case "window-keyframe":
		lane := w.lanes[req.Slot-1]
		if lane == nil || (req.Epoch != 0 && lane.epoch != req.Epoch) || lane.stream.Minimized {
			return
		}
		s.events.send(Event{
			Kind:       "window-keyframe",
			ScreenSlot: lane.slot,
			Epoch:      lane.epoch,
			WindowID:   lane.stream.WindowID,
		})
	case "window-resize":
		if s.approved.Mode != "control" {
			return
		}
		lane := w.lanes[req.Slot-1]
		if lane == nil || lane.epoch != req.Epoch {
			return
		}
		s.events.send(Event{
			Kind:       "window-resize",
			ScreenSlot: req.Slot,
			Epoch:      req.Epoch,
			WindowID:   lane.stream.WindowID,
			Width:      req.Width,
			Height:     req.Height,
		})
	case "window-focus":
		if s.approved.Mode != "control" {
			return
		}
		lane := w.lanes[req.Slot-1]
		if lane == nil || lane.epoch != req.Epoch {
			return
		}
		s.events.send(Event{
			Kind:       "window-focus",
			ScreenSlot: req.Slot,
			Epoch:      req.Epoch,
			WindowID:   lane.stream.WindowID,
		})
	}
}

func (s *hostSession) initialWindowBitrate() int {
	ceiling, budget := s.windowBitrateBudget()
	active := 1
	for _, lane := range s.windowRemote.lanes {
		if lane != nil && !lane.stream.Minimized {
			active++
		}
	}
	divisor := active + 1
	if s.windowRemote.mainPaused {
		divisor = active
	}
	capPerWindow := ceiling
	if capPerWindow < hostio.MinVideoBitrate {
		capPerWindow = 12_000_000
	}
	return max(hostio.MinVideoBitrate, min(capPerWindow, budget/max(1, divisor)))
}

func (s *hostSession) closeWindowSlot(slot uint8, epoch uint32, reason string, notifyClosed bool) {
	if slot < 1 || slot > hostio.WindowSlots {
		return
	}
	w := &s.windowRemote
	lane := w.lanes[slot-1]
	if lane == nil || (epoch != 0 && lane.epoch != epoch) {
		return
	}
	w.lanes[slot-1] = nil
	if !w.v2 {
		w.legacyActive[slot].Store(false)
	}
	w.slotActive[slot].Store(false)
	if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
		pacer.resetVideo(w.senderSlot(slot))
	}
	s.events.send(Event{Kind: "window-stop", ScreenSlot: slot, Epoch: lane.epoch, WindowID: lane.stream.WindowID})
	s.syncWindowInputGate()
	if notifyClosed {
		s.sendWindowChannel(hostio.WindowMessage{
			Kind:     "window-closed",
			Slot:     slot,
			Epoch:    lane.epoch,
			WindowID: lane.stream.WindowID,
			Reason:   reason,
		})
	}
	if !w.hasActive() && w.mainPaused {
		s.setWindowMainPaused(false)
		return
	}
	s.publishWindowState("")
}

func (s *hostSession) stopAllWindows(reason string) {
	w := &s.windowRemote
	hadAny := false
	for i, lane := range w.lanes {
		if lane == nil {
			continue
		}
		hadAny = true
		slot := uint8(i + 1)
		w.lanes[i] = nil
		if !w.v2 {
			w.legacyActive[slot].Store(false)
		}
		w.slotActive[slot].Store(false)
		if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
			pacer.resetVideo(w.senderSlot(slot))
		}
		s.events.send(Event{Kind: "window-stop", ScreenSlot: slot, Epoch: lane.epoch, WindowID: lane.stream.WindowID})
		if reason != "" {
			s.sendWindowChannel(hostio.WindowMessage{
				Kind:     "window-closed",
				Slot:     slot,
				Epoch:    lane.epoch,
				WindowID: lane.stream.WindowID,
				Reason:   reason,
			})
		}
	}
	if w.mainPaused {
		w.mainPaused = false
		if !s.mediaPaused && !s.captureFlow.paused {
			s.events.send(Event{Kind: "video-resume"})
			s.events.send(Event{Kind: "keyframe"})
		}
		s.rateConfirmed = false
	}
	if hadAny {
		s.syncWindowInputGate()
		s.publishWindowState("")
	}
}

func (s *hostSession) ensureWindowSlotCodec(slot uint8, codec string) {
	w := &s.windowRemote
	if !w.v2 || slot < 1 || slot > hostio.WindowSlots {
		return
	}
	idx := slot - 1
	if w.slotCodec[idx] == codec || w.senders[idx] == nil {
		return
	}
	track, err := webrtc.NewTrackLocalStaticSample(videoCapability(codec), hostio.WindowTrack(slot), "open-remote")
	if err != nil {
		return
	}
	if err := w.senders[idx].ReplaceTrack(track); err != nil {
		return
	}
	w.tracks[idx] = track
	w.slotCodec[idx] = codec
}

func (s *hostSession) syncWindowFormat() {
	w := &s.windowRemote
	if !w.hasActive() {
		return
	}
	lw, lh := s.streamLimit()
	fps := s.streamFPS()
	for _, lane := range w.lanes {
		if lane == nil {
			continue
		}
		s.events.send(Event{
			Kind:        "window-format",
			ScreenSlot:  lane.slot,
			Epoch:       lane.epoch,
			WindowID:    lane.stream.WindowID,
			LimitWidth:  lw,
			LimitHeight: lh,
			FPS:         fps,
		})
	}
}

func (s *hostSession) syncWindowCodec() {
	w := &s.windowRemote
	if !s.config.WindowRemote || w.channel == nil {
		return
	}
	want := s.auxiliaryCodec(w.supportsH265)
	if !w.v2 {
		want = hostio.CodecH264
	}
	codecChanged := w.codec != want
	w.codec = want
	lw, lh := s.streamLimit()
	fps := s.streamFPS()
	updated := false
	for _, lane := range w.lanes {
		if lane == nil || lane.codec == want {
			continue
		}
		updated = true
		if w.v2 {
			s.ensureWindowSlotCodec(lane.slot, want)
		}
		if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
			pacer.resetVideo(w.senderSlot(lane.slot))
		}
		lane.last = time.Time{}
		lane.codec = want
		lane.stream.Codec = want
		s.events.send(Event{
			Kind:        "window-format",
			ScreenSlot:  lane.slot,
			Epoch:       lane.epoch,
			WindowID:    lane.stream.WindowID,
			LimitWidth:  lw,
			LimitHeight: lh,
			FPS:         fps,
			Codec:       want,
		})
	}
	if codecChanged || updated {
		s.publishWindowState("")
	}
}

func (s *hostSession) handleWindowWorkerCommand(data []byte) {
	var msg struct {
		Kind         string              `json:"kind"`
		ID           string              `json:"id"`
		Event        string              `json:"event"`
		Slot         uint8               `json:"slot"`
		Epoch        uint32              `json:"epoch"`
		WindowID     uint64              `json:"windowId"`
		PID          int                 `json:"pid"`
		AppName      string              `json:"appName"`
		Title        string              `json:"title"`
		Width        int                 `json:"width"`
		Height       int                 `json:"height"`
		CanvasWidth  int                 `json:"canvasWidth"`
		CanvasHeight int                 `json:"canvasHeight"`
		ContentX     int                 `json:"contentX"`
		ContentY     int                 `json:"contentY"`
		Scale        float64             `json:"scale"`
		Minimized    bool                `json:"minimized"`
		State        string              `json:"state"`
		Reason       string              `json:"reason"`
		Error        string              `json:"error"`
		Codec        string              `json:"codec"`
		Encoder      string              `json:"encoder"`
		Capture      string              `json:"capture"`
		CaptureFPS   *float64            `json:"captureFps"`
		EncodeFPS    *float64            `json:"encodeFps"`
		CaptureMs    float64             `json:"captureMs"`
		EncodeMs     float64             `json:"encodeMs"`
		Windows      []hostio.WindowInfo `json:"windows"`
		Icons        map[string]string   `json:"icons"`
	}
	if json.Unmarshal(data, &msg) != nil {
		return
	}
	w := &s.windowRemote
	switch msg.Kind {
	case "window-list":
		valid := make([]hostio.WindowInfo, 0, len(msg.Windows))
		if w.catalog == nil {
			w.catalog = make(map[uint64]hostio.WindowInfo, len(msg.Windows))
		}
		clear(w.catalog)
		for _, item := range msg.Windows {
			if !item.Valid() {
				continue
			}
			valid = append(valid, item)
			w.catalog[item.WindowID] = item
		}
		// Keep list JSON safely below SCTP max message size.
		for len(valid) > 0 {
			out := hostio.WindowMessage{Kind: "window-list", ID: msg.ID, Windows: valid}
			if body, err := json.Marshal(out); err == nil && len(body) <= hostio.WindowMessageLimit {
				s.sendWindowChannel(out)
				break
			}
			valid = valid[:len(valid)-1]
		}
		if len(valid) == 0 {
			s.sendWindowChannel(hostio.WindowMessage{Kind: "window-list", ID: msg.ID, Windows: []hostio.WindowInfo{}})
		}
	case "window-icons":
		if len(msg.Icons) == 0 {
			return
		}
		keys := make([]string, 0, len(msg.Icons))
		for k := range msg.Icons {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		batch := make(map[string]string)
		batchBytes := 64
		flush := func() {
			if len(batch) == 0 {
				return
			}
			s.sendWindowChannel(hostio.WindowMessage{Kind: "window-icons", ID: msg.ID, Icons: batch})
			batch = make(map[string]string)
			batchBytes = 64
		}
		for _, k := range keys {
			v := msg.Icons[k]
			if len(k) == 0 || len(k) > 64 || len(v) == 0 || len(v) > 12288 {
				continue
			}
			entryBytes := len(k) + len(v) + 8
			if len(batch) > 0 && batchBytes+entryBytes > 14000 {
				flush()
			}
			batch[k] = v
			batchBytes += entryBytes
		}
		flush()
	case "window-worker":
		if msg.Slot < 1 || msg.Slot > hostio.WindowSlots {
			return
		}
		lane := w.lanes[msg.Slot-1]
		if lane == nil || lane.epoch != msg.Epoch {
			return
		}
		switch msg.Event {
		case "closed":
			reason := msg.Reason
			if reason == "" {
				reason = "closed"
			}
			s.closeWindowSlot(msg.Slot, msg.Epoch, reason, true)
		case "error":
			errText := msg.Error
			if errText == "" {
				errText = "窗口采集失败"
			}
			s.sendWindowChannel(hostio.WindowMessage{
				Kind:     "window-error",
				Slot:     msg.Slot,
				Epoch:    msg.Epoch,
				WindowID: lane.stream.WindowID,
				Error:    errText,
			})
			s.closeWindowSlot(msg.Slot, msg.Epoch, "capture-error", true)
		case "stats":
			lane.captureFPS, lane.encodeFPS = msg.CaptureFPS, msg.EncodeFPS
			if msg.CaptureMs >= 0 {
				lane.captureMs = msg.CaptureMs
			}
			if msg.EncodeMs >= 0 {
				lane.encodeMs = msg.EncodeMs
			}
			if msg.Codec == hostio.CodecH264 || msg.Codec == hostio.CodecH265 {
				lane.codec = msg.Codec
				lane.stream.Codec = msg.Codec
			}
			if msg.Encoder != "" && len(msg.Encoder) <= 128 {
				lane.encoder = msg.Encoder
				lane.stream.Encoder = msg.Encoder
			}
			if msg.Capture != "" && len(msg.Capture) <= 128 {
				lane.capture = msg.Capture
				lane.stream.Capture = msg.Capture
			}
		case "state":
			if msg.PID > 0 {
				lane.stream.PID = msg.PID
			}
			if msg.AppName != "" && len(msg.AppName) <= 160 {
				lane.stream.AppName = msg.AppName
			}
			if len(msg.Title) <= 256 {
				lane.stream.Title = msg.Title
			}
			if msg.Width > 0 && msg.Width <= 16384 {
				lane.stream.Width = msg.Width
			}
			if msg.Height > 0 && msg.Height <= 16384 {
				lane.stream.Height = msg.Height
			}
			if msg.CanvasWidth >= 0 && msg.CanvasWidth <= 16384 {
				lane.stream.CanvasWidth = msg.CanvasWidth
			}
			if msg.CanvasHeight >= 0 && msg.CanvasHeight <= 16384 {
				lane.stream.CanvasHeight = msg.CanvasHeight
			}
			if msg.ContentX >= 0 && msg.ContentX <= 8192 {
				lane.stream.ContentX = msg.ContentX
			}
			if msg.ContentY >= 0 && msg.ContentY <= 8192 {
				lane.stream.ContentY = msg.ContentY
			}
			if msg.Scale > 0 && msg.Scale <= 8 {
				lane.stream.Scale = msg.Scale
			}
			lane.stream.Minimized = msg.Minimized
			if msg.State != "" {
				lane.stream.State = msg.State
			} else if msg.Minimized {
				lane.stream.State = "minimized"
			} else {
				lane.stream.State = "streaming"
			}
			if msg.Codec == hostio.CodecH264 || msg.Codec == hostio.CodecH265 {
				s.ensureWindowSlotCodec(msg.Slot, msg.Codec)
				lane.codec = msg.Codec
				lane.stream.Codec = msg.Codec
			}
			if msg.Encoder != "" && len(msg.Encoder) <= 128 {
				lane.encoder = msg.Encoder
				lane.stream.Encoder = msg.Encoder
			}
			if msg.Capture != "" && len(msg.Capture) <= 128 {
				lane.capture = msg.Capture
				lane.stream.Capture = msg.Capture
			}
			s.publishWindowState("")
		}
	}
}

func (s *hostSession) sendWindowFrame(frame hostio.Frame) {
	if s.mediaPaused {
		return
	}
	slot, epoch, video, ok := hostio.ParseWindowFrame(frame.Data)
	if !ok {
		return
	}
	w := &s.windowRemote
	lane := w.lanes[slot-1]
	var track *webrtc.TrackLocalStaticSample
	if w.v2 {
		track = w.tracks[slot-1]
	} else if slot <= hostio.MultiScreenSlots {
		track = s.multiScreen.tracks[slot-1]
	}
	if lane == nil || lane.epoch != epoch || track == nil {
		return
	}
	previous := lane.last
	key := hostio.ContainsIDR(video)
	if previous.IsZero() && !key {
		return
	}
	if key {
		actualCodec := hostio.CodecH264
		if hostio.IsHEVC(video) {
			actualCodec = hostio.CodecH265
		}
		if w.v2 && actualCodec != w.slotCodec[slot-1] {
			s.ensureWindowSlotCodec(slot, actualCodec)
			track = w.tracks[slot-1]
		}
		lane.codec = actualCodec
		lane.stream.Codec = actualCodec
	}
	duration := time.Second / time.Duration(max(15, s.streamFPS()))
	if !previous.IsZero() {
		duration = max(time.Millisecond, min(time.Second, frame.At.Sub(previous)))
	}
	marked := hostio.MarkWindowFrameCodec(video, epoch, lane.codec == hostio.CodecH265)
	admitted, _ := writeSenderSample(s.activePeer.Load(), track, w.senderSlot(slot),
		media.Sample{Data: marked, Duration: duration}, key)
	if admitted {
		w.slotBound[slot-1] = true
		lane.last = frame.At
		s.sentBytes += int64(len(video))
		lane.sentBytes += len(video)
		lane.sentFrames++
		if lane.stream.State == "starting" {
			lane.stream.State = "streaming"
			s.publishWindowState("")
		}
	} else if frame.At.Sub(lane.lastKey) >= 500*time.Millisecond {
		lane.lastKey = frame.At
		s.events.send(Event{Kind: "window-keyframe", ScreenSlot: slot, Epoch: epoch, WindowID: lane.stream.WindowID})
	}
}

func (s *hostSession) rebalanceWindowRates(now time.Time, force bool) {
	w := &s.windowRemote
	if !s.connected || !w.hasActive() {
		return
	}
	ceiling, budget := s.windowBitrateBudget()
	w.budget = budget
	activeCount := 0
	for _, lane := range w.lanes {
		if lane != nil && !lane.stream.Minimized && lane.stream.State != "secure-desktop" && lane.stream.State != "locked" {
			activeCount++
		}
	}
	if activeCount > 0 {
		divisor := activeCount + 1
		if w.mainPaused {
			divisor = activeCount
		}
		capPerWindow := ceiling
		if capPerWindow < hostio.MinVideoBitrate {
			capPerWindow = 12_000_000
		}
		perWindow := max(hostio.MinVideoBitrate, min(capPerWindow, budget/max(1, divisor)))
		for _, lane := range w.lanes {
			if lane == nil || lane.stream.Minimized || lane.stream.State == "secure-desktop" || lane.stream.State == "locked" {
				continue
			}
			if (force && lane.rate != perWindow) || absInt(lane.rate-perWindow) > max(100_000, lane.rate/10) {
				lane.rate = perWindow
				s.events.send(Event{
					Kind:       "window-rate",
					ScreenSlot: lane.slot,
					Epoch:      lane.epoch,
					WindowID:   lane.stream.WindowID,
					Bitrate:    perWindow,
				})
			}
		}
	}
	w.lastRate = now
	if nextMax := s.computeWindowMaxSlots(); nextMax != w.maxSlots {
		s.publishWindowState("")
	}
}

func (s *hostSession) tickWindowRemote(now time.Time) {
	w := &s.windowRemote
	if !s.connected || !w.hasActive() {
		return
	}
	if now.Sub(w.lastRate) >= time.Second {
		s.rebalanceWindowRates(now, false)
	}
	seconds := now.Sub(w.reportAt).Seconds()
	if seconds >= 1 && w.channel != nil && w.channel.ReadyState() == webrtc.DataChannelStateOpen && w.channel.BufferedAmount() <= 8192 {
		samples := make([]hostio.WindowRateSample, 0, hostio.WindowSlots)
		for _, lane := range w.lanes {
			if lane == nil {
				continue
			}
			samples = append(samples, hostio.WindowRateSample{
				Slot:       lane.slot,
				Epoch:      lane.epoch,
				WindowID:   lane.stream.WindowID,
				Width:      lane.stream.Width,
				Height:     lane.stream.Height,
				TargetBps:  lane.rate,
				SentBps:    int(float64(lane.sentBytes*8) / seconds),
				FPS:        float64(lane.sentFrames) / seconds,
				CaptureFPS: lane.captureFPS,
				EncodeFPS:  lane.encodeFPS,
				CaptureMs:  lane.captureMs,
				EncodeMs:   lane.encodeMs,
				Codec:      lane.codec,
				Encoder:    lane.encoder,
				Capture:    lane.capture,
			})
			lane.sentBytes = 0
			lane.sentFrames = 0
		}
		w.reportAt = now
		if len(samples) > 0 {
			s.sendWindowChannel(hostio.WindowMessage{
				Kind:     "window-stats",
				Budget:   w.budget,
				Estimate: s.lastEstimate,
				Stats:    samples,
			})
		}
	}
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}
