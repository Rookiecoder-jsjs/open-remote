// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"fmt"
	"slices"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

type multiScreenHost struct {
	channel      *webrtc.DataChannel
	requests     chan bool
	deferred     *bool
	closed       chan struct{}
	tracks       [hostio.MultiScreenSlots]*webrtc.TrackLocalStaticSample
	senders      [hostio.MultiScreenSlots]*webrtc.RTPSender
	slotCodec    [hostio.MultiScreenSlots]string
	codec        string
	supportsH265 bool
	layout       hostio.MultiScreenLayout
	sequence     uint32
	started      bool
	waiting      time.Time
	last         [hostio.MultiScreenSlots + 1]time.Time
	lastKey      [hostio.MultiScreenSlots + 1]time.Time
	initialized  [hostio.MultiScreenSlots]bool
	rates        [hostio.MultiScreenSlots + 1]int
	lastRate     time.Time
	budget       int
	sent         [hostio.MultiScreenSlots + 1]multiScreenCounter
	pipelines    [hostio.MultiScreenSlots + 1]multiScreenPipeline
	reportAt     time.Time
}

type multiScreenCounter struct {
	bytes  int
	frames int
}

type multiScreenPipeline struct {
	encoder string
	capture string
}

func (s *hostSession) prepareMultiScreen() error {
	if !s.config.MultiScreen ||
		(s.approved.Mode != sigproto.ModeControl && s.approved.Mode != sigproto.ModeView) {
		return nil
	}
	m := &s.multiScreen
	initialCodec := hostio.CodecH264
	if slices.Contains(s.config.Codecs, hostio.CodecH265) {
		initialCodec = hostio.CodecH265
	}
	for i := range m.tracks {
		slot := uint8(i + 1)
		track, sender, err := addTrack(s.pc, videoCapability(initialCodec), hostio.MultiScreenTrack(slot))
		if err != nil {
			return err
		}
		m.tracks[i] = track
		m.senders[i] = sender
		m.slotCodec[i] = initialCodec
		go s.readMultiScreenFeedback(sender, slot, s.pc)
	}
	return nil
}

func (s *hostSession) selectMultiScreenCodec(answer string) error {
	m := &s.multiScreen
	if !s.config.MultiScreen || m.tracks[0] == nil || !hostio.SupportsMultiScreen(answer) {
		return nil
	}
	m.supportsH265 = slices.Contains(s.config.Codecs, hostio.CodecH265) &&
		slices.Contains(hostio.AdvertisedCodecs(answer), hostio.CodecH265)
	want := s.auxiliaryCodec(m.supportsH265)
	m.codec = want
	for i := range m.tracks {
		if m.slotCodec[i] == want {
			continue
		}
		track, err := webrtc.NewTrackLocalStaticSample(videoCapability(want), hostio.MultiScreenTrack(uint8(i+1)), "open-remote")
		if err != nil {
			return err
		}
		if err := m.senders[i].ReplaceTrack(track); err != nil {
			return err
		}
		m.tracks[i] = track
		m.slotCodec[i] = want
	}
	return nil
}

func (s *hostSession) ensureMultiScreenSlotCodec(slot uint8, codec string) {
	m := &s.multiScreen
	if slot < 1 || slot > hostio.MultiScreenSlots {
		return
	}
	idx := slot - 1
	if m.slotCodec[idx] == codec || m.senders[idx] == nil {
		return
	}
	track, err := webrtc.NewTrackLocalStaticSample(videoCapability(codec), hostio.MultiScreenTrack(slot), "open-remote")
	if err != nil {
		return
	}
	if err := m.senders[idx].ReplaceTrack(track); err != nil {
		return
	}
	m.tracks[idx] = track
	m.slotCodec[idx] = codec
}

func (s *hostSession) connectMultiScreen(answer string) error {
	m := &s.multiScreen
	if !s.config.MultiScreen || m.tracks[0] == nil || !hostio.SupportsMultiScreen(answer) {
		return nil
	}
	dc, err := s.pc.CreateDataChannel(hostio.MultiScreenChannel, nil)
	if err != nil {
		return err
	}
	m.channel = dc
	s.multiScreenOpen = make(chan struct{}, 1)
	m.requests = make(chan bool, 32)
	m.closed = make(chan struct{}, 1)
	dc.OnMessage(func(data webrtc.DataChannelMessage) {
		var request struct {
			Kind    string `json:"kind"`
			Enabled bool   `json:"enabled"`
		}
		if !data.IsString || len(data.Data) > 128 || json.Unmarshal(data.Data, &request) != nil || request.Kind != "multiscreen-set" {
			return
		}
		select {
		case m.requests <- request.Enabled:
		case <-s.ctx.Done():
		}
	})
	dc.OnClose(func() {
		select {
		case m.closed <- struct{}{}:
		default:
		}
	})
	// OnOpen and topology changes both enter the session loop; native workers
	// may have delivered their list before the data channel opened.
	dc.OnOpen(func() {
		select {
		case s.multiScreenOpen <- struct{}{}:
		case <-s.ctx.Done():
		}
	})
	return nil
}

func (s *hostSession) readMultiScreenFeedback(sender *webrtc.RTPSender, slot uint8, peer *webrtc.PeerConnection) {
	var last time.Time
	for {
		packets, _, err := sender.ReadRTCP()
		if err != nil {
			return
		}
		for _, packet := range packets {
			switch packet.(type) {
			case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
				if time.Since(last) >= 500*time.Millisecond {
					last = time.Now()
					kind := "multiscreen-keyframe"
					if s.windowRemote.legacyActive[slot].Load() {
						kind = "window-keyframe"
					}
					s.events.sendPeerEvent(Event{Kind: kind, ScreenSlot: slot}, peer, &s.activePeer)
				}
			}
		}
	}
}

func (s *hostSession) multiScreenTiles() []hostio.MultiScreenTile {
	m := &s.multiScreen
	if m.channel == nil || hostio.IsColorCodec(s.videoCodec) ||
		len(s.displayList.Displays) < 2 || len(s.displayList.Displays) > len(m.tracks)+1 {
		return nil
	}
	tiles := make([]hostio.MultiScreenTile, 1, len(s.displayList.Displays))
	for _, screen := range s.displayList.Displays {
		if screen.Desktop == nil || !screen.Desktop.Valid() {
			return nil
		}
		tile := hostio.MultiScreenTile{ID: screen.ID, Name: screen.Name, DesktopRect: *screen.Desktop}
		if screen.ID == s.displayList.Current {
			tiles[0] = tile
		} else {
			tile.Slot = uint8(len(tiles))
			tiles = append(tiles, tile)
		}
	}
	return tiles
}

func (s *hostSession) publishMultiScreen(problem string) {
	m := &s.multiScreen
	if m.channel == nil || m.channel.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	layout := m.layout
	if !m.started {
		layout = hostio.MultiScreenLayout{}
	}
	layout.Kind, layout.Available, layout.Error = "multiscreen-state", s.multiScreenTiles() != nil, problem
	if body, err := json.Marshal(layout); err == nil {
		_ = m.channel.SendText(string(body))
	}
}

func sameMultiScreenSlots(old, next []hostio.MultiScreenTile) bool {
	if len(old) != len(next) {
		return false
	}
	for i, tile := range old {
		found := false
		for j := i; j < len(next); j++ {
			if next[j].ID == tile.ID && (i != 0 || j == 0) {
				next[i], next[j] = next[j], next[i]
				next[i].Slot = uint8(i)
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

func (s *hostSession) refreshMultiScreen() {
	next := s.multiScreenTiles()
	if old := s.multiScreen.layout.Tiles; s.multiScreen.layout.Epoch != 0 &&
		(!sameMultiScreenSlots(old, next) || !slices.Equal(old, next)) {
		s.stopMultiScreen("被控显示器布局已更改")
		return
	}
	s.publishMultiScreen("")
}

func (s *hostSession) setMultiScreen(enabled bool) {
	m := &s.multiScreen
	if s.displayPending != nil {
		m.deferred = &enabled
		return
	}
	if !enabled {
		s.stopMultiScreen("")
		return
	}
	if !s.windowRemote.v2 && s.windowRemote.hasActive() {
		s.stopAllWindows("multiscreen-active")
	} else if s.windowRemote.mainPaused {
		s.setWindowMainPaused(false)
	}
	if m.layout.Epoch != 0 {
		s.publishMultiScreen("")
		return
	}
	tiles := s.multiScreenTiles()
	if tiles == nil || !s.qualityReady || (s.pending != nil && !s.pendingAutomatic) ||
		s.displayPending != nil || s.pendingVideo != nil || s.modePending != "" || s.codecChange != nil {
		s.publishMultiScreen("多屏暂不可用，请稍后重试")
		return
	}
	m.sequence++
	if m.sequence == 0 {
		m.sequence++
	}
	m.layout = hostio.MultiScreenLayout{Epoch: m.sequence, Tiles: tiles}
	m.waiting = time.Now()
	m.last = [hostio.MultiScreenSlots + 1]time.Time{}
	m.initialized = [hostio.MultiScreenSlots]bool{}
	m.rates = [hostio.MultiScreenSlots + 1]int{}
	m.lastRate = time.Time{}
	m.budget = 0
	m.sent = [hostio.MultiScreenSlots + 1]multiScreenCounter{}
	m.pipelines = [hostio.MultiScreenSlots + 1]multiScreenPipeline{}
	m.reportAt = m.waiting
	s.tickMultiScreen(time.Now())
}

func (s *hostSession) stopMultiScreen(problem string) {
	m := &s.multiScreen
	if m.layout.Epoch != 0 {
		s.events.setMultiScreenInput(&s.inputState, nil)
		s.events.send(Event{Kind: "multiscreen-stop", Epoch: m.layout.Epoch})
		s.resetMultiScreenVideo()
		m.layout = hostio.MultiScreenLayout{}
		m.started = false
		s.rateConfirmed = false // restore normal single-screen budget on the next tick
	}
	s.publishMultiScreen(problem)
}

func (s *hostSession) handleMultiScreenWorker(data []byte) {
	var state struct {
		Epoch   uint32 `json:"epoch"`
		Error   string `json:"error"`
		Slot    uint8  `json:"slot"`
		Encoder string `json:"encoder"`
		Capture string `json:"capture"`
	}
	if json.Unmarshal(data, &state) != nil || state.Epoch == 0 || state.Epoch != s.multiScreen.layout.Epoch {
		return
	}
	if state.Error != "" {
		s.stopMultiScreen("辅助屏采集或编码失败")
	} else if state.Slot > 0 && int(state.Slot) < len(s.multiScreen.layout.Tiles) &&
		state.Encoder != "" && len(state.Encoder) <= 128 && len(state.Capture) <= 128 {
		s.multiScreen.pipelines[state.Slot] = multiScreenPipeline{state.Encoder, state.Capture}
	}
}

// Reserve a codec floor for every active encoder, then distribute the
// remainder by area and recent content cadence. Zero suspends auxiliary
// streams when the available budget cannot cover their codec floors.
func allocateMultiScreen(total int, tiles []hostio.MultiScreenTile, active []bool) [hostio.MultiScreenSlots + 1]int {
	var rates [hostio.MultiScreenSlots + 1]int
	floor := hostio.MinVideoBitrate
	if len(tiles) == 0 {
		return rates
	}
	if total < len(tiles)*floor {
		rates[0] = max(floor, total)
		return rates
	}
	var weights [hostio.MultiScreenSlots + 1]int64
	var sum int64
	for i, tile := range tiles {
		weight := int64(tile.Width) * int64(tile.Height)
		if active[i] {
			weight *= 3
		}
		weights[i], sum = weight, sum+weight
	}
	left := total - len(tiles)*floor
	for i := range tiles {
		rates[i] = floor + int(int64(left)*weights[i]/sum)
		total -= rates[i]
	}
	rates[0] += total
	return rates
}

func (s *hostSession) tickMultiScreen(now time.Time) {
	m := &s.multiScreen
	if m.layout.Epoch == 0 || !s.connected {
		return
	}
	missingFirstFrame := !m.started
	for slot := 1; slot < len(m.layout.Tiles); slot++ {
		if m.last[slot].IsZero() && m.rates[slot] > 0 {
			missingFirstFrame = true
		}
	}
	if missingFirstFrame && now.Sub(m.waiting) >= 10*time.Second {
		s.stopMultiScreen("辅助屏启动超时或链路带宽不足")
		return
	}
	if s.displayPending != nil || s.pending != nil || s.pendingVideo != nil || s.modePending != "" || now.Sub(m.lastRate) < time.Second || now.Before(s.automaticRetry) {
		return
	}
	ceiling, _ := s.pathBitrate(s.qualityCeiling)
	if elapsed := now.Sub(s.sentWindow); elapsed >= time.Second && s.videoSent {
		s.sentRate = int(float64(s.sentBytes*8) / elapsed.Seconds())
		s.sentBytes, s.sentWindow = 0, now
	}
	m.budget = videoBitrate(s.lastEstimate, ceiling)
	if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
		p := entry.(*measuredPacer)
		m.budget = min(m.budget, p.senderPathVideoBudget())
		cur, peak := p.takeRTT(now)
		s.updateProtection(now, p, peerLoss(s.activePeer.Load()), cur, peak)
	}
	s.reportMultiScreenRates(now)
	desired := m.shares(m.budget, now)
	if !m.started && desired[1] == 0 {
		return
	}
	if s.rateBaseline > desired[0] || !s.rateConfirmed {
		// Release bandwidth now, and wait for the primary ACK before raising
		// another encoder's target against the newly available bandwidth.
		if m.started {
			s.limitMultiScreenAux(desired, now)
		}
		s.requestMultiScreenPrimary(desired[0], now)
		return
	}
	if !m.started {
		m.started = true
		s.events.setMultiScreenInput(&s.inputState, &m.layout)
		s.publishMultiScreen("")
	}
	s.applyMultiScreenAux(desired, now)
	if desired[0] > s.rateBaseline+s.rateBaseline/10 {
		s.requestMultiScreenPrimary(desired[0], now)
	}
}

func (m *multiScreenHost) shares(budget int, now time.Time) [hostio.MultiScreenSlots + 1]int {
	var active [hostio.MultiScreenSlots + 1]bool
	for i := range m.layout.Tiles {
		active[i] = now.Sub(m.last[i]) < 750*time.Millisecond
	}
	return allocateMultiScreen(budget, m.layout.Tiles, active[:])
}

func (s *hostSession) limitMultiScreenAux(rates [hostio.MultiScreenSlots + 1]int, now time.Time) {
	for slot := 1; slot < len(s.multiScreen.layout.Tiles); slot++ {
		rates[slot] = min(rates[slot], s.multiScreen.rates[slot])
	}
	s.applyMultiScreenAux(rates, now)
}

func (s *hostSession) requestMultiScreenPrimary(rate int, now time.Time) {
	s.automaticSequence++
	id := fmt.Sprintf("a%x_%x", s.automaticNonce, s.automaticSequence)
	s.pending = &hostio.QualityMessage{ID: id, Target: rate}
	s.pendingAutomatic, s.automaticStarted, s.automaticWarned = true, now, false
	s.events.send(Event{Kind: "quality-set", ID: id, Bitrate: rate})
}

func (s *hostSession) applyMultiScreenAux(rates [hostio.MultiScreenSlots + 1]int, now time.Time) {
	m := &s.multiScreen
	lw, lh := s.streamLimit()
	fps := s.streamFPS()
	codec := s.auxiliaryCodec(m.supportsH265)
	m.codec = codec
	for i, tile := range m.layout.Tiles {
		if i == 0 || m.rates[i] == rates[i] {
			continue
		}
		if !m.initialized[i-1] {
			if rates[i] == 0 {
				continue
			}
			m.initialized[i-1] = true
			s.ensureMultiScreenSlotCodec(tile.Slot, codec)
			s.events.send(Event{Kind: "multiscreen-start", Epoch: m.layout.Epoch, ScreenSlot: tile.Slot,
				Display: tile.ID, Bitrate: rates[i], FPS: fps, LimitWidth: lw, LimitHeight: lh, Codec: codec})
		} else {
			s.events.send(Event{Kind: "multiscreen-rate", Epoch: m.layout.Epoch, ScreenSlot: tile.Slot, Bitrate: rates[i]})
			if m.rates[i] == 0 && rates[i] > 0 {
				// Do not count paused time as RTP duration. A fresh keyframe
				// also resynchronizes a viewer that joined presentation late.
				m.last[i] = time.Time{}
				m.waiting = now
				s.events.send(Event{Kind: "multiscreen-keyframe", ScreenSlot: tile.Slot})
			}
		}
		m.rates[i] = rates[i]
	}
	m.lastRate = now
}

func (s *hostSession) syncMultiScreenFormat() {
	m := &s.multiScreen
	if m.layout.Epoch == 0 {
		return
	}
	lw, lh := s.streamLimit()
	fps := s.streamFPS()
	for i, tile := range m.layout.Tiles {
		if i == 0 || !m.initialized[i-1] {
			continue
		}
		s.events.send(Event{Kind: "multiscreen-format", Epoch: m.layout.Epoch, ScreenSlot: tile.Slot,
			LimitWidth: lw, LimitHeight: lh, FPS: fps})
	}
}

func (s *hostSession) syncMultiScreenCodec() {
	m := &s.multiScreen
	if !s.config.MultiScreen || m.layout.Epoch == 0 {
		return
	}
	want := s.auxiliaryCodec(m.supportsH265)
	if m.codec == want {
		return
	}
	m.codec = want
	lw, lh := s.streamLimit()
	fps := s.streamFPS()
	for i, tile := range m.layout.Tiles {
		if i == 0 || !m.initialized[i-1] {
			continue
		}
		s.ensureMultiScreenSlotCodec(tile.Slot, want)
		if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
			pacer.resetVideo(tile.Slot)
		}
		m.last[i] = time.Time{}
		s.events.send(Event{Kind: "multiscreen-format", Epoch: m.layout.Epoch, ScreenSlot: tile.Slot,
			LimitWidth: lw, LimitHeight: lh, FPS: fps, Codec: want})
	}
}

func (s *hostSession) sendMultiScreenFrame(frame hostio.Frame) {
	if s.mediaPaused {
		return
	}
	m := &s.multiScreen
	slot, epoch, video, ok := hostio.ParseMultiScreen(frame.Data)
	if !ok || !m.started || epoch != m.layout.Epoch || int(slot) >= len(m.layout.Tiles) || m.rates[slot] == 0 {
		return
	}
	previous := m.last[slot]
	key := hostio.ContainsIDR(video)
	if previous.IsZero() && !key {
		return
	}
	if key {
		actualCodec := hostio.CodecH264
		if hostio.IsHEVC(video) {
			actualCodec = hostio.CodecH265
		}
		if actualCodec != m.slotCodec[slot-1] {
			s.ensureMultiScreenSlotCodec(slot, actualCodec)
		}
	}
	duration := time.Second / time.Duration(max(15, s.streamFPS()))
	if !previous.IsZero() {
		duration = max(time.Millisecond, min(time.Second, frame.At.Sub(previous)))
	}
	hevc := m.slotCodec[slot-1] == hostio.CodecH265
	admitted, _ := writeSenderSample(s.activePeer.Load(), m.tracks[slot-1], slot,
		media.Sample{Data: hostio.MarkMultiScreenFrameCodec(video, epoch, hevc), Duration: duration}, key)
	if admitted {
		m.last[slot] = frame.At
		s.sentBytes += int64(len(video))
		m.sent[slot].bytes += len(video)
		m.sent[slot].frames++
	} else if frame.At.Sub(m.lastKey[slot]) >= 500*time.Millisecond {
		m.lastKey[slot] = frame.At
		s.events.send(Event{Kind: "multiscreen-keyframe", ScreenSlot: slot})
	}
}

func (s *hostSession) resetMultiScreenVideo() {
	if pacer := boundedSender(s.activePeer.Load()); pacer != nil {
		for _, tile := range s.multiScreen.layout.Tiles[1:] {
			pacer.resetVideo(tile.Slot)
		}
	}
}

func (s *hostSession) reportMultiScreenRates(now time.Time) {
	m := &s.multiScreen
	seconds := now.Sub(m.reportAt).Seconds()
	if !m.started || seconds < 1 || m.channel.BufferedAmount() > 8192 {
		return
	}
	samples := make([]hostio.MultiScreenRateSample, 0, len(m.layout.Tiles))
	for i, tile := range m.layout.Tiles {
		rate := m.rates[i]
		pipeline := m.pipelines[i]
		if i == 0 {
			rate = s.rateBaseline
			pipeline = multiScreenPipeline{s.videoState.Encoder, s.videoState.Capture}
		}
		samples = append(samples, hostio.MultiScreenRateSample{Display: tile.ID, TargetBps: rate,
			SentBps: int(float64(m.sent[i].bytes*8) / seconds), FPS: float64(m.sent[i].frames) / seconds,
			Encoder: pipeline.encoder, Capture: pipeline.capture})
		m.sent[i] = multiScreenCounter{}
	}
	m.reportAt = now
	if body, err := json.Marshal(hostio.MultiScreenStats{Kind: "multiscreen-stats", Epoch: m.layout.Epoch,
		Budget: m.budget, Estimate: s.lastEstimate, Screens: samples}); err == nil {
		_ = m.channel.SendText(string(body))
	}
}
