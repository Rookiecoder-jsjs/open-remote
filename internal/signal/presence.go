// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"time"

	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

// hostKeySuffix marks a device's host connection in broker.devices, next to
// its controller-only presence ("user/id"). filesKeySuffix marks its
// independent file-transfer host slot so desktop control and file transfer
// never block or interrupt each other.
const (
	hostReturnGrace   = 5 * time.Second
	takeoverLeaseTTL  = 12 * time.Second
	hostKeySuffix     = "#host"
	filesKeySuffix    = "#files"
	terminalKeySuffix = "#terminal"
)

// takeoverLease reserves an account host briefly for the device/session that
// just evicted an active controller via POST /api/account/devices/{id}/takeover,
// preventing a displaced controller's automatic rejoin from stealing the slot back.
type takeoverLease struct {
	viewer *peer // an approved request reserves the slot for one live join
	user   string
	key    string
	device string
	until  time.Time
}

func (l takeoverLease) allows(id identity) bool {
	if id.User != l.user {
		return false
	}
	if l.key != "" && id.key == l.key {
		return true
	}
	return l.device != "" && id.Device == l.device
}

func (b *broker) activeTakeoverLocked(baseKey string) (takeoverLease, bool) {
	lease, ok := b.takeovers[baseKey]
	if !ok {
		return takeoverLease{}, false
	}
	if !time.Now().Before(lease.until) {
		delete(b.takeovers, baseKey)
		return takeoverLease{}, false
	}
	return lease, true
}

func (b *broker) takeoverBlockedLocked(baseKey string, id identity) bool {
	lease, ok := b.activeTakeoverLocked(baseKey)
	return ok && !lease.allows(id)
}

func (b *broker) takeoverAllowsLocked(baseKey string, id identity) bool {
	lease, ok := b.activeTakeoverLocked(baseKey)
	return ok && lease.allows(id)
}

var (
	errAccountHostUnavailable = errors.New("对方设备在线，远控服务暂不可用")
	errAccountHostBusy        = errors.New("该设备当前有传入会话")
	errAccountHostDisabled    = errors.New("对方尚未开启同账号控制")
	errDeviceOffline          = errors.New("设备不存在或已离线")
)

type liveDevice struct {
	owner            identity
	device           Device
	requests         chan joinRequest
	busy             bool
	lanBusy          bool // Set only on the authenticated desktop presence, never on the host worker.
	resident         bool
	resetting        bool
	takenOver        bool
	pairedDesktop    bool
	takeoverApproval bool
	takeoverMessages chan Message
	pendingTakeover  *pendingTakeover
	pairDone         <-chan struct{}
	done             <-chan struct{}
	returnUntil      time.Time // only on the persistent directory connection
	controllerOnly   bool
	// The requesting device while busy (account sessions).
	replacement  *accountPair
	controllerID string
	controller   *DeviceLabel
	stopPresence context.CancelFunc
	cancelPair   context.CancelCauseFunc
	// changed wakes a presence connection to tell its client that the
	// account's device list changed (kind "devices").
	changed chan struct{}
	// notifications wakes a presence connection to tell its client that
	// server-wide admin notifications changed (kind "notifications").
	notifications chan struct{}
	// listApps wakes a presence connection to scan installed apps for a
	// quick-launch picker request.
	listApps       chan string
	tools          chan toolEvent
	updates        chan deviceUpdate
	displayReady   bool
	displayHost    *liveDevice
	displayTarget  *liveDevice
	displayInvites chan DisplayInvitation
	invite         DisplayInvitation
}

// lanBusyLocked reports an independently authorised desktop session. It
// cannot be disconnected or taken over via an account request.
func (b *broker) lanBusyLocked(key string) bool {
	p := b.devices[key]
	return p != nil && p.lanBusy && b.config.Accounts.alive(p.owner)
}

// devicesChangedLocked tells the account's presence clients to refresh
// their device list. Hosts are not told: the agent treats any unexpected
// message as an error. Call with b.mu held.
func (b *broker) devicesChangedLocked(user string) {
	for _, entry := range b.devices {
		if entry.controllerOnly && entry.owner.User == user {
			select {
			case entry.changed <- struct{}{}:
			default:
			}
		}
	}
	for w := range b.watchers {
		if w.owner.User == user {
			select {
			case w.changed <- struct{}{}:
			default:
			}
		}
	}
}

// watcher is a signed-in client that only listens for device changes, e.g.
// a browser, which is not a device of the account.
type watcher struct {
	owner         identity
	changed       chan struct{}
	notifications chan struct{}
	stop          context.CancelFunc
}

// accountEvents (GET /api/account/events) is a WebSocket that tells a
// signed-in client when the account's devices change ("devices"), without
// registering a device. Browsers cannot set headers on a WebSocket and the
// token must stay out of URLs, so the first message authenticates:
// {"kind":"auth","token":"…"}; the reply is "ready" (or "error").
func (b *broker) accountEvents(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	p, closeConn := b.upgrade(w, r, "")
	if p == nil {
		return
	}
	defer closeConn()
	ctx, stop := context.WithCancel(r.Context())
	defer stop()
	wait, cancel := context.WithTimeout(ctx, 8*time.Second)
	auth, err := expect(wait, p, nil, "auth")
	cancel()
	if err != nil {
		p.send(ctx, Message{Kind: "error", Error: "请先登录"})
		return
	}
	owner, ok := b.config.Accounts.authenticate("Bearer " + auth.Token)
	if !ok {
		p.send(ctx, Message{Kind: "error", Error: "请重新登录"})
		return
	}
	if !b.claimAccount(p, owner.User) {
		p.send(ctx, Message{Kind: "error", Error: "服务器连接数已满", ErrorCode: sigproto.ErrServerFull})
		return
	}
	entry := &watcher{owner: owner, changed: make(chan struct{}, 1), notifications: make(chan struct{}, 1), stop: stop}
	b.mu.Lock()
	if !b.config.Accounts.alive(owner) {
		b.mu.Unlock()
		p.send(ctx, Message{Kind: "error", Error: "请重新登录"})
		return
	}
	b.watchers[entry] = struct{}{}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.watchers, entry)
		b.mu.Unlock()
	}()
	if p.send(ctx, Message{Kind: "ready", Account: true, Expires: owner.Expires}) != nil {
		return
	}
	ticker := time.NewTicker(12 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			if !b.config.Accounts.alive(owner) || ping(ctx, p) != nil {
				return
			}
		case <-entry.changed:
			if p.send(ctx, Message{Kind: "devices"}) != nil {
				return
			}
		case <-entry.notifications:
			if p.send(ctx, Message{Kind: "notifications"}) != nil {
				return
			}
		case <-p.done:
			return
		case <-ctx.Done():
			return
		}
	}
}

func (b *broker) devicesChanged(user string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.devicesChangedLocked(user)
}

func (b *broker) accountHost(w http.ResponseWriter, r *http.Request) {
	b.accountPresenceWithSuffix(w, r, false, hostKeySuffix)
}

func (b *broker) accountFilesHost(w http.ResponseWriter, r *http.Request) {
	b.accountPresenceWithSuffix(w, r, false, filesKeySuffix)
}

// Controller-only presence cannot receive sessions, even if a client tries to
// register itself as accepting. It has a separate role for backwards safety.
func (b *broker) accountControllerPresence(w http.ResponseWriter, r *http.Request) {
	b.accountPresenceWithSuffix(w, r, true, "")
}

func (b *broker) accountPresenceWithSuffix(w http.ResponseWriter, r *http.Request, controllerOnly bool, suffix string) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	p, closeConn := b.upgrade(w, r, owner.User)
	if p == nil {
		return
	}
	defer closeConn()
	ctx, stopPresence := context.WithCancel(r.Context())
	defer stopPresence()
	wait, cancel := context.WithTimeout(ctx, 8*time.Second)
	registration, err := expect(wait, p, nil, "register")
	cancel()
	if err != nil || registration.Device == nil {
		p.send(ctx, Message{Kind: "error", Error: "设备登记信息无效"})
		return
	}
	device := *registration.Device
	valid := validDevice(device)
	if controllerOnly {
		valid = !device.Accepts && deviceRule.MatchString(device.ID) && validDeviceName(device.Name) &&
			(slices.Contains([]string{"macos", "windows", "android", "linux", "ios"}, device.Platform))
	} else if suffix == terminalKeySuffix {
		valid = device.Accepts && deviceRule.MatchString(device.ID) && validDeviceName(device.Name) && owner.Device == device.ID && (device.Platform == "macos" || device.Platform == "windows" || device.Platform == "linux")
	} else if suffix == filesKeySuffix {
		valid = device.Accepts && deviceRule.MatchString(device.ID) && validDeviceName(device.Name) &&
			(owner.Device == "" || owner.Device == device.ID) &&
			slices.Contains([]string{"macos", "windows", "linux"}, device.Platform)
	}
	if !valid {
		p.send(ctx, Message{Kind: "error", Error: "设备登记信息无效"})
		return
	}
	// Never trust client-supplied runtime status.
	device.Online, device.Busy = false, false
	device.DisplayReady, device.LANBusy = false, false
	device.Wallpaper = ""
	device.Name = strings.TrimSpace(device.Name)
	device.LastSeen = time.Now().Unix()
	// The app's own presence is the hardware reporter. Its host and file
	// channels come and go independently of the app and carry no hardware.
	reportsMetadata := controllerOnly && (owner.Device == "" || owner.Device == device.ID)
	device = normalizeDeviceVersion(device, controllerOnly && owner.Device == device.ID)
	if reportsMetadata {
		device.Details = device.Details.Cleaned()
	} else {
		device.Details = nil
	}
	device.CanWake = false
	if device.Tools && controllerOnly && owner.Device == device.ID &&
		(device.Platform == "windows" || device.Platform == "macos" || device.Platform == "linux") {
		device.WakeInterfaces = validWakeInterfaces(device.WakeInterfaces)
	} else {
		device.Tools, device.WakeInterfaces = false, nil
	}
	resident := registration.Resident && suffix == hostKeySuffix && device.Accepts
	entry := &liveDevice{owner: owner, device: device, requests: make(chan joinRequest, 1), resident: resident, controllerOnly: controllerOnly, stopPresence: stopPresence, changed: make(chan struct{}, 1), notifications: make(chan struct{}, 1), listApps: make(chan string, 4), tools: make(chan toolEvent, 8)}
	entry.done = p.done
	entry.takeoverApproval = registration.TakeoverApproval
	if controllerOnly {
		if entry.takeoverApproval && owner.Device == device.ID {
			entry.takeoverMessages = make(chan Message, 4)
		}
		entry.device.Accepts = false
		if device.CanUpdate {
			entry.updates = make(chan deviceUpdate, 1)
		}
		if owner.Device == device.ID && mobileDisplayPlatform(device.Platform) {
			entry.displayInvites = make(chan DisplayInvitation, 1)
		}
	}
	// A signed-in app keeps a controller-only presence for its device; when
	// it also accepts sessions it adds a host connection (#host) and a file
	// transfer host connection (#files) for the same device under separate keys.
	baseKey := owner.User + "/" + device.ID
	key := baseKey + suffix
	b.mu.Lock()
	for _, counterpart := range []string{baseKey, baseKey + hostKeySuffix, baseKey + filesKeySuffix, baseKey + terminalKeySuffix} {
		if counterpart == key {
			continue
		}
		if other := b.devices[counterpart]; other != nil && other.owner.key != owner.key {
			b.mu.Unlock()
			p.send(ctx, Message{Kind: "error", Error: "设备已经在线或登录已失效"})
			return
		}
	}
	current := b.devices[key]
	// A path handoff can register before the dead presence socket expires.
	// Only replace the directory channel, never a host, file or display lease.
	replace := current != nil && registration.ReplacePresence && controllerOnly &&
		current.controllerOnly && owner.Device == device.ID && current.owner.Device == owner.Device &&
		owner.key != "" && current.owner.key == owner.key && current.displayHost == nil &&
		current.displayTarget == nil && b.devices[baseKey+displayKeySuffix] == nil
	if (current != nil && !replace) || !b.config.Accounts.alive(owner) {
		b.mu.Unlock()
		p.send(ctx, Message{Kind: "error", Error: "设备已经在线或登录已失效"})
		return
	}
	if suffix != filesKeySuffix && suffix != terminalKeySuffix {
		saved, saveErr := b.config.Accounts.saveDevice(owner.User, device, reportsMetadata)
		if saveErr != nil {
			b.mu.Unlock()
			p.send(ctx, Message{Kind: "error", Error: "无法登记设备"})
			return
		}
		if saved.Renamed && saved.Name != "" {
			entry.device.Name = saved.Name
			entry.device.Renamed = true
		}
	}
	b.config.Accounts.recordSource(owner.User, device.ID, p.sourceIP)
	b.devices[key] = entry
	if suffix == hostKeySuffix {
		if presence := b.devices[baseKey]; presence != nil {
			presence.returnUntil = time.Time{}
		}
	}
	if replace {
		current.stopPresence()
	}
	if device.UpdateFailed {
		b.noteUpdateRollbackLocked(baseKey, device.AppVersion)
	}
	b.devicesChangedLocked(owner.User)
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		if b.devices[key] == entry {
			delete(b.devices, key)
			if suffix == hostKeySuffix && entry.pairedDesktop && !entry.takenOver {
				b.expectHostReturnLocked(baseKey, entry)
			}
			if entry.displayHost != nil {
				entry.displayHost.stopPresence()
			}
			if display := b.devices[baseKey+displayKeySuffix]; controllerOnly && display != nil {
				display.stopPresence()
			}
			if suffix != filesKeySuffix && suffix != terminalKeySuffix {
				_ = b.config.Accounts.touchBoundDevice(owner.User, device.ID, time.Now().Unix())
			}
			b.devicesChangedLocked(owner.User)
		}
		b.mu.Unlock()
		select {
		case abandoned := <-entry.requests:
			close(abandoned.done)
		default:
		}
	}()
	// Old clients ignore this capability, and new clients never send updates
	// to servers which do not opt in. A lost presence drops the flag.
	canReportLAN := controllerOnly && owner.Device == device.ID &&
		slices.Contains([]string{"macos", "windows", "linux"}, device.Platform)
	if p.send(ctx, Message{Kind: "ready", Account: true, Resident: resident, Expires: owner.Expires, DisplayReady: entry.displayInvites != nil, LANBusySupported: canReportLAN}) != nil {
		return
	}
	ticker := time.NewTicker(12 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case message := <-entry.takeoverMessages:
			if p.send(ctx, message) != nil {
				return
			}
		case message := <-p.in:
			if entry.takeoverMessages != nil && message.Kind == "takeover-answer" {
				b.answerTakeover(baseKey, entry, message)
				continue
			}
			if canReportLAN && message.Kind == "lan-busy" {
				b.mu.Lock()
				if b.devices[baseKey] == entry && entry.lanBusy != message.LANBusy {
					entry.lanBusy = message.LANBusy
					b.devicesChangedLocked(owner.User)
				}
				b.mu.Unlock()
				continue
			}
			if entry.displayInvites == nil || message.Kind != "display-ready" {
				return
			}
			b.mu.Lock()
			if entry.displayReady != message.DisplayReady {
				entry.displayReady = message.DisplayReady
				if !entry.displayReady && entry.displayHost != nil {
					entry.displayHost.stopPresence()
				}
				b.devicesChangedLocked(owner.User)
			}
			b.mu.Unlock()
		case invite := <-entry.displayInvites:
			if p.send(ctx, Message{Kind: "display-invite", DisplayInvite: &invite}) != nil {
				return
			}
		case request := <-entry.requests:
			if request.account && !request.assist {
				request.verified = request.boundDevices(owner, device.ID)
			}
			request.valid = func() bool { return b.config.Accounts.alive(owner) && b.config.Accounts.alive(request.viewerIdentity) }
			if request.hostUser == "" {
				request.hostUser, request.hostDeviceID = owner.User, device.ID
			}
			request.hostName = entry.device.Name
			pairCtx, cancelPair := context.WithCancelCause(ctx)
			b.mu.Lock()
			if entry.takenOver && !b.takeoverAllowsLocked(baseKey, request.viewerIdentity) {
				entry.busy, entry.resetting, entry.takenOver, entry.controllerID, entry.controller, entry.replacement = false, false, false, "", nil, nil
				b.devicesChangedLocked(owner.User)
				b.mu.Unlock()
				cancelPair(nil)
				_ = request.viewer.send(ctx, Message{Kind: "error", Error: errAccountHostBusy.Error(), ErrorCode: "account_host_busy"})
				close(request.done)
				continue
			}
			entry.cancelPair = cancelPair
			entry.pairDone = pairCtx.Done()
			b.mu.Unlock()
			if resident {
				// Admit one waiting viewer during cleanup, never reuse consent.
				request.onUnpaired = func() {
					b.mu.Lock()
					defer b.mu.Unlock()
					entry.busy, entry.controllerID, entry.controller, entry.replacement, entry.cancelPair = false, "", nil, nil, nil
					entry.pendingTakeover = nil
					entry.resetting = true
					b.devicesChangedLocked(owner.User)
				}
			}
			b.pair(pairCtx, p, request)
			cancelPair(nil)
			b.mu.Lock()
			entry.cancelPair = nil
			b.mu.Unlock()
			close(request.done)
			if !resident {
				return
			}
			if !resetHost(ctx, p) {
				return
			}
			b.mu.Lock()
			entry.resetting = false
			entry.takenOver = false
			b.devicesChangedLocked(owner.User)
			b.mu.Unlock()
		case <-ticker.C:
			if !b.config.Accounts.alive(owner) || ping(ctx, p) != nil {
				return
			}
		case <-entry.changed:
			if p.send(ctx, Message{Kind: "devices"}) != nil {
				return
			}
		case <-entry.notifications:
			if p.send(ctx, Message{Kind: "notifications"}) != nil {
				return
			}
		case reqID := <-entry.listApps:
			if p.send(ctx, Message{Kind: "list-apps", RequestID: reqID}) != nil {
				return
			}
		case tool := <-entry.tools:
			if p.send(ctx, Message{Kind: "device-tool", Tool: &tool}) != nil {
				return
			}
		case update := <-entry.updates:
			if p.send(ctx, Message{Kind: "device-update", Update: &update.DeviceUpdate}) != nil {
				return
			}
		case <-p.done:
			return
		case <-ctx.Done():
			return
		}
	}
}

// A single-use agent exits after pairing. Keep the directory actionable only
// while the same login's persistent connection survives. Never retain the
// agent, its requests, or approval. A fresh registration supersedes the timer.
func (b *broker) expectHostReturnLocked(key string, host *liveDevice) {
	p := b.devices[key]
	if p == nil || p.owner.key != host.owner.key || !host.device.Accepts {
		return
	}
	until := time.Now().Add(hostReturnGrace)
	p.returnUntil = until
	time.AfterFunc(hostReturnGrace, func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.devices[key] == p && p.returnUntil == until {
			p.returnUntil = time.Time{}
			b.devicesChangedLocked(p.owner.User)
		}
	})
}

func (p *liveDevice) awaitingHost() bool {
	return p != nil && time.Now().Before(p.returnUntil)
}

// Only an approved account session with a device-bound login is eligible.
// Never evict a responsive viewer, trust a claimed Source alone, or reuse approval.
type accountPair struct {
	owner  identity
	mode   string
	viewer *peer
}

func (p *accountPair) matches(id identity, request joinRequest) bool {
	return p != nil && id.key != "" && id.key == p.owner.key && id.User == p.owner.User &&
		id.Device != "" && id.Device == p.owner.Device && id.Device == request.source &&
		request.mode == p.mode && (p.mode == ModeControl || p.mode == ModeView)
}

// A matching join may race the old viewer's shutdown. Even a responsive
// socket in that case means "retry later", not "a different controller".
func (b *broker) retrySameController(ctx context.Context, id identity, target string, request joinRequest) bool {
	b.mu.Lock()
	entry := b.devices[id.User+"/"+target+hostKeySuffix]
	if entry == nil || !entry.busy || !entry.replacement.matches(id, request) {
		b.mu.Unlock()
		return false
	}
	old := entry.replacement.viewer
	b.mu.Unlock()
	// This peer belongs only to the original pair. The host must end it and
	// register again before a normal join can reach the approval step.
	probe, cancel := context.WithTimeout(ctx, 350*time.Millisecond)
	defer cancel()
	if old.ws.Ping(probe) != nil && ctx.Err() == nil {
		old.ws.CloseNow()
	}
	return true
}

// The source in a join is a claim, not proof. Only the authenticated sessions
// of two distinct installations on this account can authorize direct access.
// Browsers and older, unbound sessions still go through local confirmation.
func (r joinRequest) boundDevices(host identity, target string) bool {
	viewer := r.viewerIdentity
	return r.account && !r.assist && viewer.User != "" && viewer.User == host.User &&
		deviceRule.MatchString(target) && target == host.Device &&
		deviceRule.MatchString(r.source) && r.source == viewer.Device && r.source != target
}

func (b *broker) selectDevice(id identity, target string, request joinRequest) error {
	if !deviceRule.MatchString(target) {
		return errDeviceOffline
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if request.mode == ModeView || request.mode == ModeControl {
		if err := b.checkControlCompatibilityLocked(id, id.User+"/"+target, true); err != nil {
			return err
		}
	}
	if request.mode == ModeTerminal {
		// Bind both endpoints to authenticated installations. A terminal listener is
		// single use. Remove only its reservation so the next peer can join while
		// this one stays paired. It never acquires the desktop control lease.
		key := id.User + "/" + target + terminalKeySuffix
		entry := b.devices[key]
		if id.Device == "" || id.Device != request.source || id.Device == target || !deviceRule.MatchString(id.Device) {
			return errors.New("终端要求使用已绑定的另一台设备")
		}
		if entry == nil || entry.owner.Device != target || !b.config.Accounts.alive(entry.owner) {
			return errors.New("设备离线或终端服务暂不可用")
		}
		request.viewerIdentity = id
		request.account = true
		if src := b.devices[id.User+"/"+id.Device]; src != nil && src.owner.key == id.key {
			request.requester = &DeviceLabel{Name: src.device.Name, Platform: src.device.Platform}
		}
		select {
		case entry.requests <- request:
			delete(b.devices, key)
			return nil
		default:
			return errors.New("终端正忙")
		}
	}
	suffix := hostKeySuffix
	if request.mode == ModeFiles {
		suffix = filesKeySuffix
	}
	if suffix == hostKeySuffix {
		baseKey := id.User + "/" + target
		if b.lanBusyLocked(baseKey) || b.takeoverBlockedLocked(baseKey, id) {
			return errAccountHostBusy
		}
		if l, ok := b.activeTakeoverLocked(baseKey); ok && l.viewer != nil && l.viewer != request.viewer {
			return errAccountHostBusy
		}
		if b.devices[baseKey+displayKeySuffix] != nil {
			return errAccountHostBusy
		}
	}
	entry := b.devices[id.User+"/"+target+suffix]
	if entry == nil || !b.config.Accounts.alive(entry.owner) {
		if request.mode == ModeFiles {
			if presence := b.devices[id.User+"/"+target]; presence != nil && b.config.Accounts.alive(presence.owner) {
				return errors.New("对方尚未开启文件传输服务")
			}
			if host := b.devices[id.User+"/"+target+hostKeySuffix]; host != nil && b.config.Accounts.alive(host.owner) {
				return errors.New("对方尚未开启文件传输服务")
			}
			return errDeviceOffline
		}
		if presence := b.devices[id.User+"/"+target]; presence != nil && b.config.Accounts.alive(presence.owner) {
			return errAccountHostUnavailable
		}
		return errDeviceOffline
	}
	if entry.controllerOnly || !entry.device.Accepts {
		if request.mode == ModeFiles {
			return errors.New("对方尚未开启文件传输服务")
		}
		return errAccountHostDisabled
	}
	if entry.busy {
		if request.mode == ModeFiles {
			return errors.New("该设备当前已有文件传输会话")
		}
		return errAccountHostBusy
	}
	entry.busy = true
	if suffix == hostKeySuffix && b.takeoverAllowsLocked(id.User+"/"+target, id) {
		delete(b.takeovers, id.User+"/"+target)
	}
	if request.mode != ModeFiles {
		b.devicesChangedLocked(id.User)
	}
	if request.mode == ModeControl || request.mode == ModeView {
		request.onPaired = func(mode string, viewer *peer) {
			b.mu.Lock()
			defer b.mu.Unlock()
			entry.pairedDesktop = true
			if id.Device != "" && id.Device == request.source {
				entry.replacement = &accountPair{owner: id, mode: mode, viewer: viewer}
			}
			b.devicesChangedLocked(id.User)
		}
	}
	request.viewerIdentity = id
	request.account = true
	entry.controllerID, entry.controller = "", nil
	if deviceRule.MatchString(request.source) {
		entry.controllerID = request.source
		source := b.devices[id.User+"/"+request.source]
		if source == nil {
			source = b.devices[id.User+"/"+request.source+hostKeySuffix]
		}
		if source != nil && source.owner.key == id.key {
			request.requester = &DeviceLabel{Name: source.device.Name, Platform: source.device.Platform}
			entry.controller = request.requester
		} else {
			entry.controllerID = ""
		}
	}
	select {
	case entry.requests <- request:
		return nil
	default:
		entry.busy = false
		return fmt.Errorf("目标设备正忙")
	}
}

// Keep an authenticated join open across the short single-use agent gap.
// Subscribe before checking to avoid losing a registration. A competing
// session or a revoked login never inherits the old approval.
func (b *broker) awaitHostRegistration(ctx context.Context, id identity, target string, req joinRequest) error {
	key := id.User + "/" + target
	b.mu.Lock()
	if b.takeoverBlockedLocked(key, id) {
		b.mu.Unlock()
		return errAccountHostBusy
	}
	presence := b.devices[key]
	deadline := time.Now().Add(450 * time.Millisecond)
	if b.takeoverAllowsLocked(key, id) {
		deadline = time.Now().Add(hostReturnGrace)
	} else if presence.awaitingHost() {
		deadline = presence.returnUntil
	} else if old := b.devices[key+hostKeySuffix]; old != nil && old.busy && old.replacement.matches(id, req) {
		// The previous viewer closed before the broker removed its host.
		deadline = time.Now().Add(hostReturnGrace)
	} else if !req.restart && old == nil {
		b.mu.Unlock()
		return errAccountHostUnavailable
	}
	b.mu.Unlock()
	wait, cancel := context.WithDeadline(ctx, deadline)
	defer cancel()
	w := &watcher{owner: id, changed: make(chan struct{}, 1), stop: cancel}
	b.mu.Lock()
	b.watchers[w] = struct{}{}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.watchers, w)
		b.mu.Unlock()
	}()
	for {
		b.mu.Lock()
		if b.takeoverBlockedLocked(key, id) {
			b.mu.Unlock()
			return errAccountHostBusy
		}
		host := b.devices[id.User+"/"+target+hostKeySuffix]
		ready := host != nil && !host.busy && (req.takeoverID == "" || !host.resetting) && b.config.Accounts.alive(id)
		lost := !req.restart && (presence == nil || b.devices[key] != presence ||
			!b.config.Accounts.alive(presence.owner) || (host != nil && host.owner.key != presence.owner.key))
		b.mu.Unlock()
		if lost {
			return errAccountHostUnavailable
		}
		if ready && wait.Err() == nil {
			select {
			case <-req.viewer.done:
				return errAccountHostUnavailable
			default:
				return b.selectDevice(id, target, req)
			}
		}
		select {
		case <-wait.Done():
			return errAccountHostUnavailable
		case <-req.viewer.done:
			return errAccountHostUnavailable
		case <-w.changed:
		}
	}
}

// pair always sends end. A separate barrier also covers early local failures,
// crossed ICE messages and denied requests. Never feed those to the next pair.
func resetHost(ctx context.Context, p *peer) bool {
	wait, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if p.send(wait, Message{Kind: "reset-host"}) != nil {
		return false
	}
	for {
		select {
		case msg := <-p.in:
			if msg.Kind == "host-idle" {
				return true
			}
		case <-p.done:
			return false
		case <-wait.Done():
			return false
		}
	}
}
