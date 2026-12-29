// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"errors"
	"time"

	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

// The POST records intent only. Bind the actual consent to the next live
// desktop join, the current pair and the host's separate directory socket.
type pendingTakeover struct {
	owner    identity
	presence *liveDevice
	until    time.Time
	id       string
	answer   chan string
}

func (b *broker) armTakeoverLocked(host, presence *liveDevice, id identity, target string) error {
	if !host.takeoverApproval || presence == nil || presence.takeoverMessages == nil ||
		host.owner.key != presence.owner.key || host.owner.Device != target ||
		host.cancelPair == nil || host.resetting || host.takenOver ||
		!b.config.Accounts.alive(host.owner) {
		return errAccountHostUnavailable
	}
	if id.key == "" || !deviceRule.MatchString(id.Device) || id.Device == target {
		return errors.New("接管要求使用已绑定的另一台设备")
	}
	if old := host.pendingTakeover; old != nil && (old.answer != nil || time.Now().Before(old.until) && old.owner.key != id.key) {
		return errAccountHostBusy
	}
	host.pendingTakeover = &pendingTakeover{owner: id, presence: presence, until: time.Now().Add(takeoverLeaseTTL)}
	return nil
}

func (b *broker) answerTakeover(key string, presence *liveDevice, msg Message) {
	b.mu.Lock()
	defer b.mu.Unlock()
	host := b.devices[key+hostKeySuffix]
	if host == nil || b.devices[key] != presence {
		return
	}
	p := host.pendingTakeover
	if p != nil && p.presence == presence && p.id != "" && p.id == msg.RequestID {
		select {
		case p.answer <- msg.Mode:
		default:
		}
	}
}

func (b *broker) prepareTakeover(ctx context.Context, id identity, target string, req *joinRequest) error {
	if req.mode != ModeView && req.mode != ModeControl || !deviceRule.MatchString(target) {
		return nil
	}
	key := id.User + "/" + target
	b.mu.Lock()
	defer b.mu.Unlock()
	host := b.devices[key+hostKeySuffix]
	if host == nil || host.pendingTakeover == nil || host.pendingTakeover.owner.key != id.key {
		return nil
	}
	p := host.pendingTakeover
	if p.answer != nil {
		return errAccountHostBusy
	}
	defer func() {
		if host.pendingTakeover == p {
			host.pendingTakeover = nil
		}
	}()
	req.viewerIdentity, req.account, req.hostUser = id, true, id.User
	valid := func() bool {
		return ctx.Err() == nil && host.pendingTakeover == p && host.busy && !host.resetting &&
			!host.takenOver && host.cancelPair != nil && b.devices[key+hostKeySuffix] == host &&
			b.devices[key] == p.presence && b.devices[key+displayKeySuffix] == nil && !b.lanBusyLocked(key) &&
			req.boundDevices(host.owner, target) && b.config.Accounts.alive(id) && b.config.Accounts.alive(host.owner)
	}
	if !time.Now().Before(p.until) || !valid() {
		return errAccountHostBusy
	}
	if err := b.checkControlCompatibilityLocked(id, key, false); err != nil {
		return err
	}
	if allowed, _ := b.relayAllowed(*req); !allowed && (b.config.RelayOnly || req.relayOnly) {
		return errors.New("当前账号不允许使用中继")
	}
	challenge, err := randomHex(16)
	if err != nil {
		return errAccountHostUnavailable
	}
	p.id, p.answer = challenge, make(chan string, 1)
	offer := Message{Kind: "takeover-request", RequestID: p.id, Source: id.Device, Mode: req.mode}
	if src := b.devices[id.User+"/"+id.Device]; src != nil && src.owner.key == id.key {
		offer.Requester = &DeviceLabel{Name: src.device.Name, Platform: src.device.Platform}
	}
	pairDone := host.pairDone
	// Never hold the directory lock during I/O or the human decision.
	b.mu.Unlock()
	mode := p.ask(ctx, req.viewer, pairDone, offer)
	b.mu.Lock()
	if mode != ModeView && (mode != ModeControl || req.mode != ModeControl) {
		return errors.New("被控端拒绝连接或确认超时")
	}
	if !valid() {
		return errAccountHostBusy
	}
	select {
	case <-req.viewer.done:
		return errAccountHostUnavailable
	case <-p.presence.done:
		return errAccountHostUnavailable
	case <-pairDone:
		return errAccountHostUnavailable
	default:
	}
	req.takeoverID, req.mode = p.id, mode
	b.takeovers[key] = takeoverLease{user: id.User, key: id.key, device: id.Device, viewer: req.viewer, until: time.Now().Add(takeoverLeaseTTL)}
	host.endForTakeoverLocked()
	return nil
}

func (p *pendingTakeover) ask(ctx context.Context, viewer *peer, pairDone <-chan struct{}, offer Message) string {
	wait, cancel := context.WithTimeout(ctx, consentTTL)
	defer cancel()
	if viewer.send(wait, Message{Kind: "waiting"}) != nil {
		return ""
	}
	select {
	case p.presence.takeoverMessages <- offer:
	default:
		return ""
	}
	return p.waitAnswer(wait, viewer.done, pairDone)
}

func (p *pendingTakeover) waitAnswer(wait context.Context, viewerDone, pairDone <-chan struct{}) string {
	select {
	case mode := <-p.answer:
		if wait.Err() == nil {
			return mode
		}
	case <-wait.Done():
	case <-pairDone:
	case <-p.presence.done:
	case <-viewerDone:
	}
	select {
	case p.presence.takeoverMessages <- Message{Kind: "takeover-ended", RequestID: p.id}:
	default:
	}
	return ""
}

func (host *liveDevice) endForTakeoverLocked() {
	host.replacement = nil
	host.takenOver = true
	if host.resident {
		host.resetting = true
		if host.cancelPair != nil {
			host.cancelPair(endCause(sigproto.ErrTakenOver))
		}
	} else {
		host.stopPresence()
	}
}
