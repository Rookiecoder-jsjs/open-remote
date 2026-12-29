// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"fmt"
	"slices"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

// Only the host session loop owns these fields. Never reuse an answer across
// peers, source changes, encoder changes or native helper replacements.
type streamNegotiation struct {
	needsProbe bool
	probe      *encoderProbe
	worker     bool
	serial     uint64
	peer       *webrtc.PeerConnection
	offer      hostio.QualityMessage
	agreed     []hostio.StreamMode
	trial      *streamTrial
}
type streamTrial struct {
	id        string
	previous  hostio.QualityMessage
	applied   *hostio.QualityMessage
	restoring bool
	failure   string
	marked    bool
}

func (s *hostSession) streamCandidates() []hostio.StreamMode {
	if !s.stream.worker || !s.videoFormatReady || s.videoCodec != hostio.CodecH265 || s.softDecodeH265 ||
		s.videoBackend == "software" || s.approved.Mode == sigproto.ModeDisplay {
		return nil
	}
	return s.displayStreamModes()
}

func (s *hostSession) displayStreamModes() []hostio.StreamMode {
	for _, d := range s.displayList.Displays {
		if d.ID != s.displayList.Current {
			continue
		}
		w, h := d.PixelWidth, d.PixelHeight
		if d.Virtual && d.CurrentMode != nil {
			w, h = d.CurrentMode.Width, d.CurrentMode.Height
		}
		if w == 0 || h == 0 {
			w, h = d.Width, d.Height
		}
		return hostio.StreamCandidates(w, h, capSenderFPS(240, s.senderSourceFPS()))
	}
	return nil
}

// Local machine only. Never let a peer supply dimensions or start a GPU job.
// The worker probes on the actual capture GPU. Adaptive bitrate ticks do not
// reopen encoders. A new source / encoder invalidates previous results.
type encoderProbe struct {
	id                                        string
	peer                                      *webrtc.PeerConnection
	display, preference, backend, gpu, driver string
	requested, supported                      []hostio.StreamMode
	deadline                                  time.Time
	unverified                                bool
}

func (p *encoderProbe) matches(s *hostSession, modes []hostio.StreamMode) bool {
	return p != nil && p.peer == s.pc && p.display == s.displayList.Current && p.preference == s.videoBackend &&
		p.backend == s.videoState.EncoderBackend && p.gpu == s.videoState.GPUName && p.driver == s.videoState.GPUDriverVersion &&
		slices.Equal(p.requested, modes)
}

func (s *hostSession) prepareStreamProbe(candidates []hostio.StreamMode) {
	n := &s.stream
	if !n.needsProbe || len(candidates) == 0 {
		n.probe = nil
		return
	}
	if n.probe.matches(s, candidates) {
		return
	}
	n.serial++
	p := &encoderProbe{
		id: fmt.Sprintf("p%x-%x", s.automaticNonce, n.serial), peer: s.pc, display: s.displayList.Current,
		preference: s.videoBackend, backend: s.videoState.EncoderBackend, gpu: s.videoState.GPUName, driver: s.videoState.GPUDriverVersion,
		requested: candidates, deadline: time.Now().Add(12 * time.Second),
	}
	n.probe = p
	// Bound the request to a nominal rate. Live rate control and the actual
	// first-picture deadline still apply when the user selects a mode.
	rate := hostio.DefaultVideoBitrate
	if s.qualityCeiling > 0 {
		rate = min(rate, s.qualityCeiling)
	}
	s.events.send(Event{Kind: "stream-probe", ID: p.id, StreamModes: candidates, Backend: p.preference, Bitrate: rate})
}

func (s *hostSession) acceptProbeResult(m hostio.QualityMessage) {
	p := s.stream.probe
	if p == nil || p.id != m.ID || p.deadline.IsZero() || !p.matches(s, s.streamCandidates()) || !hostio.ValidStreamModes(m.StreamModes) {
		return
	}
	p.unverified = m.Error != "" || time.Now().After(p.deadline)
	p.deadline = time.Time{}
	if !p.unverified {
		p.supported = hostio.IntersectStreamModes(p.requested, m.StreamModes)
	}
	s.offerStreamModes()
}

func (s *hostSession) expireStreamProbe(now time.Time) {
	if p := s.stream.probe; p != nil && !p.deadline.IsZero() && !now.Before(p.deadline) {
		p.deadline = time.Time{}
		p.unverified = true
		s.offerStreamModes()
	}
}

func (s *hostSession) testedStreamModes(modes []hostio.StreamMode) []hostio.StreamMode {
	if !s.stream.needsProbe {
		return modes
	}
	p := s.stream.probe
	if !p.matches(s, modes) || !p.deadline.IsZero() || p.unverified {
		return nil
	}
	return p.supported
}

func (p *encoderProbe) blocks() []hostio.StreamBlock {
	if p == nil {
		return nil
	}
	reason := "encode"
	if !p.deadline.IsZero() {
		reason = "probing"
	} else if p.unverified {
		reason = "unverified"
	}
	var blocked []hostio.StreamBlock
	for _, candidate := range p.requested {
		if !slices.ContainsFunc(p.supported, func(m hostio.StreamMode) bool { return m.Width == candidate.Width && m.Height == candidate.Height }) {
			blocked = append(blocked, hostio.StreamBlock{Width: candidate.Width, Height: candidate.Height, Reason: reason})
		}
	}
	return blocked
}

func (s *hostSession) offerStreamModes() {
	n := &s.stream
	if !s.qualityReady || !s.qualityOpen || s.quality == nil || !n.worker {
		return
	}
	candidates := s.streamCandidates()
	s.prepareStreamProbe(candidates)
	modes := s.testedStreamModes(candidates)
	blocks := n.probe.blocks()
	if n.peer == s.pc && n.offer.ID != "" && n.offer.StreamID == s.displayList.Current && n.offer.EncoderBackend == s.videoBackend && slices.Equal(n.offer.StreamModes, modes) && slices.Equal(n.offer.StreamBlocks, blocks) {
		return
	}
	if len(modes) == 0 && n.offer.ID == "" && len(s.displayStreamModes()) == 0 {
		return
	}
	n.serial++
	n.peer = s.pc
	n.agreed = nil
	n.offer = hostio.QualityMessage{Kind: "stream-offer", ID: fmt.Sprintf("m%x-%x", s.automaticNonce, n.serial), StreamCapsVersion: hostio.StreamCapsVersion,
		Codec: hostio.CodecH265, EncoderBackend: s.videoBackend, StreamID: s.displayList.Current, StreamModes: modes, StreamBlocks: blocks}
	s.sendQuality(n.offer)
}
func (s *hostSession) handleStreamControl(m hostio.QualityMessage) {
	if !hostio.ValidStreamControl(m) {
		return
	}
	n := &s.stream
	if m.Kind == "stream-answer" {
		if n.peer != s.pc || m.ID != n.offer.ID || !n.worker || n.agreed != nil {
			return
		}
		n.agreed = append([]hostio.StreamMode{}, hostio.IntersectStreamModes(n.offer.StreamModes, m.StreamModes)...)
		reply := n.offer
		reply.Kind = "stream-options"
		reply.StreamModes = n.agreed
		s.sendQuality(reply)
		return
	}
	t := n.trial
	if t == nil || !t.marked || t.restoring || t.id != m.ID || t.applied == nil ||
		t.applied.Width != m.Width || t.applied.Height != m.Height || s.pendingVideo == nil {
		return
	}
	reply := *t.applied
	s.stream.trial = nil
	s.finishVideoFormat(reply, true)
}

func (s *hostSession) canTrial(request *hostio.QualityMessage) bool {
	n := &s.stream
	if n.peer != s.pc || request.StreamID == "" || request.StreamID != n.offer.ID || !request.FixedSize ||
		n.offer.StreamID != s.displayList.Current || n.offer.EncoderBackend != s.videoBackend ||
		s.multiScreen.layout.Epoch != 0 || s.mainVideoPaused() || s.windowRemote.activeRateSum() > 0 || s.codecChange != nil {
		return false
	}
	for _, m := range hostio.IntersectStreamModes(s.testedStreamModes(s.streamCandidates()), n.agreed) {
		if m.Width == request.LimitWidth && m.Height == request.LimitHeight {
			request.FPS = min(request.FPS, m.FPS)
			return true
		}
	}
	return false
}

func (s *hostSession) waitingForStream() bool {
	return s.stream.trial != nil && s.stream.trial.applied != nil && !s.stream.trial.restoring
}

// Bound the encoder's first picture without enlarging IPC, RTP or the pacer.
// T5 charges headers and repair headroom independently of the media payload.
func (s *hostSession) streamKeyBudget() int {
	p := boundedSender(s.activePeer.Load())
	if p == nil {
		return 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.keyPayloadBudget()
}

// Caller holds p.mu. Leave framing and header room within the existing
// recovery deadline. An encoder hint never authorizes larger packets.
func (p *senderPacer) keyPayloadBudget() int {
	return min(3_900_000, max(0, (max(p.videoCapacity(), p.recoveryCapacity())-2048)*92/100))
}

// The local scheduler and peer PLI share one keyframe retry path.
// A rejected AU can have been truncated at the first over-budget packet.
// Recheck that lower bound against the current allowance before degrading it.
func (p *senderPacer) keyframeEvent() Event {
	event := Event{Kind: "keyframe"}
	if p == nil {
		return event
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.needIDR[0] && p.rejectedKeyCost > max(p.videoCapacity(), p.recoveryCapacity()) {
		event.KeyframeBytes = p.keyPayloadBudget()
	}
	return event
}

func (s *hostSession) rollbackStream(reason string) {
	t := s.stream.trial
	if t == nil || t.restoring {
		return
	}
	t.failure = reason
	t.restoring = true
	if s.videoTimer != nil {
		s.videoTimer.Stop()
	}
	previous := t.previous
	s.automaticSequence++
	previous.ID = fmt.Sprintf("r%x_%x", s.automaticNonce, s.automaticSequence)
	previous.Kind = "set-video"
	s.startVideoFormat(previous, false)
}

// A native acknowledgement is provisional until the viewer presents the
// marked picture. Keep pendingVideo set to serialize display and codec changes.
func (s *hostSession) streamFormatReply(reply *hostio.QualityMessage) bool {
	t := s.stream.trial
	if t == nil {
		return false
	}
	if t.restoring {
		reply.ID = t.id
		reply.Error = t.failure
		s.pendingVideo.FixedSize = t.previous.FixedSize
		s.stream.trial = nil
		return false
	}
	if reply.Error != "" {
		s.stream.trial = nil
		return false
	}
	t.applied = reply
	if reply.Width != s.pendingVideo.LimitWidth || reply.Height != s.pendingVideo.LimitHeight {
		s.rollbackStream("采集尺寸与请求不一致，已恢复之前的分辨率")
		return true
	}
	s.videoTimer = time.NewTimer(5 * time.Second)
	s.videoTimeout = s.videoTimer.C
	s.invalidateCaptureVideo(!reply.FreshFormatKeyframe)
	return true
}
