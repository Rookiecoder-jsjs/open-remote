// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func accountError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

func (b *broker) requestIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	if b.config.TrustedProxy != nil && b.config.TrustedProxy.Equal(net.ParseIP(host)) {
		// Only the configured reverse proxy can supply this single, overwritten header.
		if values := r.Header.Values("X-Real-IP"); len(values) == 1 {
			if ip := net.ParseIP(values[0]); ip != nil {
				return ip.String()
			}
		}
	}
	return host
}

func decodeAccountJSON(w http.ResponseWriter, r *http.Request, input any) bool {
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
	decoder.DisallowUnknownFields()
	control := http.NewResponseController(w)
	_ = control.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer control.SetReadDeadline(time.Time{})
	if decoder.Decode(input) != nil || decoder.Decode(new(json.RawMessage)) != io.EOF {
		accountError(w, 400, "请求格式无效")
		return false
	}
	return true
}

func (b *broker) createCaptcha(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	if !b.admit("captcha", b.requestIP(r)) {
		accountError(w, 429, "请求过多，请稍后再试")
		return
	}
	challenge, _, err := b.captchas.create(time.Now())
	if err != nil {
		accountError(w, 503, "无法生成图形验证码，请稍后再试")
		return
	}
	writeJSON(w, http.StatusCreated, challenge)
}

func (b *broker) canRegister(w http.ResponseWriter) bool {
	if !b.config.Accounts.registrationAllowed() {
		accountError(w, 403, errRegistrationClosed.Error())
		return false
	}
	if b.config.Mailer == nil {
		accountError(w, 503, "服务器未配置邮件服务，暂不支持注册")
		return false
	}
	return true
}

func (b *broker) sendRegisterCode(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	if !b.canRegister(w) {
		return
	}
	if !b.admit("email_code", b.requestIP(r)) {
		accountError(w, 429, "请求过多，请稍后再试")
		return
	}
	var input struct {
		Email       string `json:"email"`
		CaptchaID   string `json:"captchaId"`
		CaptchaCode string `json:"captchaCode"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	email := canonicalUser(input.Email)
	if !validEmail(email) {
		accountError(w, 400, "请输入有效的邮箱地址")
		return
	}
	now := time.Now()
	if !b.captchas.verify(input.CaptchaID, input.CaptchaCode, now) {
		accountError(w, 400, "图形验证码错误或已过期")
		return
	}
	exists, err := b.config.Accounts.exists(email)
	if err != nil {
		accountError(w, 503, "账号服务暂不可用")
		return
	}
	code, err := b.emailCodes.beginSend(email, now)
	if errors.Is(err, errEmailCodeRate) {
		accountError(w, 429, err.Error())
		return
	}
	if err != nil {
		accountError(w, 503, "邮件服务繁忙，请稍后再试")
		return
	}
	if !b.canRegister(w) {
		_, _ = b.emailCodes.finishSend(email, "", now, false)
		return
	}
	// An address that has an account gets the same answer, cooldown and wait.
	// An empty code leaves nothing that could complete a sign-up.
	if exists {
		code = ""
		err = b.config.Mailer.SendAccountExists(r.Context(), email)
	} else {
		err = b.config.Mailer.SendVerificationCode(r.Context(), email, code, emailCodeTTL)
	}
	if err != nil {
		log.Printf("send verification email failed: %v", err)
		_, _ = b.emailCodes.finishSend(email, "", time.Now(), false)
		accountError(w, 503, "验证码发送失败，请稍后重试")
		return
	}
	expires, err := b.emailCodes.finishSend(email, code, time.Now(), true)
	if err != nil {
		accountError(w, 503, "验证码发送失败，请稍后重试")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"expires":  expires.Unix(),
		"cooldown": int(emailCodeCooldown / time.Second),
	})
}

func (b *broker) accountCredentials(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	ip := b.requestIP(r)
	if !b.admit("credentials", ip) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input Credentials
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	if !validLoginDevice(input.Device) {
		accountError(w, 400, "设备信息无效")
		return
	}
	select {
	case b.passwordChecks <- struct{}{}:
		defer func() { <-b.passwordChecks }()
	default:
		accountError(w, 429, "账号服务正忙，请稍后再试")
		return
	}
	if r.URL.Path == "/api/accounts/register" {
		user := canonicalUser(input.User)
		if err := validateNewAccount(user, input.Password); err != nil {
			accountError(w, 400, err.Error())
			return
		}
		// The code comes first: only the mailbox owner may learn that the
		// address already has an account.
		b.config.Accounts.deleteMu.RLock()
		defer b.config.Accounts.deleteMu.RUnlock()
		invited := b.inviteCodes != nil && b.inviteCodes.verifyAndConsume(user, input.Code, time.Now())
		if !invited {
			if !b.canRegister(w) {
				return
			}
			if !emailCodeRule.MatchString(strings.TrimSpace(input.Code)) {
				accountError(w, 400, "请输入 6 位邮箱验证码")
				return
			}
			if !b.emailCodes.verifyAndConsume(user, input.Code, time.Now()) {
				accountError(w, 400, "邮箱验证码错误或已过期")
				return
			}
		}
		version, err := b.config.Accounts.registerFrom(input, b.clientIP(r), invited)
		if err != nil {
			createAccountError(w, err)
			return
		}
		b.config.Accounts.audit(AuditEvent{Type: "register", User: user, IP: b.clientIP(r)})
		session, err := b.config.Accounts.createSessionFrom(user, input.Device, version, b.clientIP(r), sessionBasic)
		if err != nil {
			accountError(w, 503, "账号已注册，请重新登录")
			return
		}
		b.config.Accounts.audit(AuditEvent{Type: "login", User: user, IP: b.clientIP(r), Device: deviceIDOf(input.Device), Detail: "注册"})
		if input.Device != nil {
			b.devicesChanged(session.User)
		}
		writeJSON(w, http.StatusCreated, session)
		return
	}
	if input.Code != "" {
		accountError(w, 400, "请求格式无效")
		return
	}
	result, err := b.config.Accounts.login(input, b.clientIP(r))
	if err != nil {
		loginError(w, err)
		return
	}
	if result.Session == nil {
		// The password was right; the second factor finishes the sign-in.
		writeJSON(w, 200, map[string]any{
			"twoFactorRequired": true, "ticket": result.Ticket, "expires": result.TicketExpires.Unix(),
		})
		return
	}
	if input.Device != nil {
		b.devicesChanged(result.Session.User)
	}
	writeJSON(w, 200, result.Session)
}

func createAccountError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errRegistrationClosed):
		accountError(w, 403, err.Error())
	case errors.Is(err, errAccountExists):
		accountError(w, 409, err.Error())
	case errors.Is(err, errAccountsFull):
		accountError(w, 503, err.Error())
	default:
		accountError(w, 503, "无法创建账号，请稍后再试")
	}
}

func loginError(w http.ResponseWriter, err error) {
	var locked lockedError
	switch {
	case errors.Is(err, errDevicesFull):
		accountError(w, 409, err.Error())
	case errors.As(err, &locked):
		writeJSON(w, 423, map[string]any{"error": err.Error(), "code": "account_locked", "until": locked.until.Unix()})
	case errors.Is(err, errAccountDisabled):
		writeJSON(w, 403, map[string]string{"error": err.Error(), "code": "account_disabled"})
	case errors.Is(err, errTwoFactorTicket):
		writeJSON(w, 401, map[string]string{"error": err.Error(), "code": "two_factor_expired"})
	case errors.Is(err, errTwoFactorCode):
		writeJSON(w, 401, map[string]string{"error": err.Error(), "code": "two_factor_invalid"})
	default:
		accountError(w, 401, err.Error())
	}
}

// loginTwoFactor (POST /api/accounts/login/2fa) exchanges the ticket from a
// password sign-in and a TOTP or recovery code for a session.
func (b *broker) loginTwoFactor(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	ip := b.requestIP(r)
	if !b.admit("credentials", ip) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input struct {
		Ticket string `json:"ticket"`
		Code   string `json:"code"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	session, ticket, err := b.config.Accounts.completeTwoFactor(input.Ticket, input.Code, b.clientIP(r))
	if err != nil {
		loginError(w, err)
		return
	}
	if ticket.device != nil {
		b.devicesChanged(session.User)
	}
	writeJSON(w, 200, session)
}

func twoFactorError(w http.ResponseWriter, err error) {
	var locked lockedError
	switch {
	case errors.As(err, &locked):
		writeJSON(w, 423, map[string]any{"error": err.Error(), "code": "account_locked", "until": locked.until.Unix()})
	case errors.Is(err, errTwoFactorCode):
		writeJSON(w, 400, map[string]string{"error": err.Error(), "code": "two_factor_invalid"})
	case errors.Is(err, errTwoFactorOn), errors.Is(err, errTwoFactorOff):
		accountError(w, 409, err.Error())
	case errors.Is(err, errTwoFactorSetup):
		accountError(w, 410, err.Error())
	case err.Error() == "密码不正确":
		writeJSON(w, 400, map[string]string{"error": err.Error(), "code": "password_invalid"})
	default:
		accountError(w, 503, "两步验证服务暂不可用")
	}
}

// getTwoFactor (GET /api/account/2fa) reports whether 2FA is on.
func (b *broker) getTwoFactor(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	writeJSON(w, 200, b.config.Accounts.twoFactorStatus(id.User))
}

// setupTwoFactor (POST /api/account/2fa/setup) creates a pending secret.
func (b *broker) setupTwoFactor(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	setup, err := b.config.Accounts.beginTwoFactor(id.User)
	if err != nil {
		twoFactorError(w, err)
		return
	}
	writeJSON(w, 200, setup)
}

// enableTwoFactor (POST /api/account/2fa/enable) confirms the pending secret
// with a code. Other sessions end; the caller gets a new session and the
// recovery codes, shown once.
func (b *broker) enableTwoFactor(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	if !b.admit("two_factor", id.User) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input struct {
		Code string `json:"code"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	codes, session, err := b.config.Accounts.enableTwoFactor(id, input.Code, b.clientIP(r))
	if err != nil {
		twoFactorError(w, err)
		return
	}
	b.endOtherSessions(id.User, session.Token)
	writeJSON(w, 200, map[string]any{"recoveryCodes": codes, "session": session})
}

// endOtherSessions closes live connections whose session no longer counts
// (after the session version changed), except the given token's.
func (b *broker) endOtherSessions(user, keepToken string) {
	keep := ""
	if keepToken != "" {
		keep = tokenKey(keepToken)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, entry := range b.devices {
		if entry.owner.User == user && entry.owner.key != keep && !b.config.Accounts.alive(entry.owner) {
			entry.stopPresence()
		}
	}
	for watcher := range b.watchers {
		if watcher.owner.User == user && watcher.owner.key != keep && !b.config.Accounts.alive(watcher.owner) {
			watcher.stop()
		}
	}
	b.devicesChangedLocked(user)
}

// disableTwoFactor (POST /api/account/2fa/disable) needs password and code.
func (b *broker) disableTwoFactor(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	if !b.admit("two_factor", id.User) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input struct {
		Password string `json:"password"`
		Code     string `json:"code"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	select {
	case b.passwordChecks <- struct{}{}:
		defer func() { <-b.passwordChecks }()
	default:
		accountError(w, 429, "账号服务正忙，请稍后再试")
		return
	}
	if err := b.config.Accounts.disableTwoFactor(id.User, input.Password, input.Code, b.clientIP(r)); err != nil {
		twoFactorError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// regenerateRecoveryCodes (POST /api/account/2fa/recovery) replaces the
// recovery codes after a code check.
func (b *broker) regenerateRecoveryCodes(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	if !b.admit("two_factor", id.User) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input struct {
		Code string `json:"code"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	codes, err := b.config.Accounts.regenerateRecoveryCodes(id.User, input.Code, b.clientIP(r))
	if err != nil {
		twoFactorError(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"recoveryCodes": codes})
}

func (b *broker) accountDevices(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	devices, err := b.config.Accounts.knownDevices(id.User)
	if err != nil {
		accountError(w, 503, "无法读取设备列表")
		return
	}
	b.mu.Lock()
	// A live, approved, device-bound controller is still online while its
	// directory socket changes paths. This confers no host or tool capability.
	controllers := map[string]bool{}
	for _, target := range devices {
		host := b.devices[id.User+"/"+target.ID+hostKeySuffix]
		if host == nil {
			continue
		}
		pair := host.replacement
		if !host.busy || pair == nil || pair.owner.User != id.User || pair.owner.Device == "" {
			continue
		}
		select {
		case <-pair.viewer.done:
			continue
		default:
		}
		if b.config.Accounts.alive(pair.owner) {
			controllers[pair.owner.Device] = true
		}
	}
	for i := range devices {
		key := id.User + "/" + devices[i].ID
		presence, host, files := b.devices[key], b.devices[key+hostKeySuffix], b.devices[key+filesKeySuffix]
		if presence != nil && !b.config.Accounts.alive(presence.owner) {
			presence = nil
		}
		if host != nil && !b.config.Accounts.alive(host.owner) {
			host = nil
		}
		if files != nil && !b.config.Accounts.alive(files.owner) {
			files = nil
		}
		live := presence
		if live == nil {
			live = host
		}
		if live == nil {
			live = files
		}
		if live != nil {
			name, renamed, assistID := devices[i].Name, devices[i].Renamed, devices[i].AssistID
			var details *DeviceDetails
			if devices[i].Platform == live.device.Platform {
				details = devices[i].Details
			}
			devices[i] = live.device
			devices[i].Name, devices[i].Renamed, devices[i].AssistID = name, renamed, assistID
			devices[i].Details = details
			devices[i].Online = true
			devices[i].FilesOnline = files != nil && files.device.Accepts
			devices[i].DisplayReady = presence != nil && presence.displayReady && presence.displayHost == nil
			devices[i].Accepts = host != nil && host.device.Accepts || host == nil && presence.awaitingHost()
			devices[i].Tools = presence != nil && presence.device.Tools && devices[i].Accepts
			devices[i].LANBusy = presence != nil && presence.lanBusy
			devices[i].Busy = devices[i].LANBusy || host != nil && host.busy
			devices[i].ControllerID, devices[i].Controller = "", nil
			if !devices[i].LANBusy && host != nil && host.busy {
				devices[i].ControllerID, devices[i].Controller = host.controllerID, host.controller
			}
		} else if controllers[devices[i].ID] {
			devices[i].Online = true
			devices[i].Accepts, devices[i].Tools, devices[i].FilesOnline, devices[i].DisplayReady = false, false, false, false
		} else if relay, _ := b.wakeRelayLocked(id.User, "", devices[i].WakeInterfaces); relay != nil {
			devices[i].CanWake = true
		}
		devices[i].WakeInterfaces = nil
	}
	b.mu.Unlock()
	for i := range devices {
		devices[i].Wallpaper = b.config.Accounts.wallpaperVersion(id.User, devices[i].ID)
		devices[i].QuickLaunch = b.config.Accounts.quickLaunchVersion(id.User, devices[i].ID)
	}
	slices.SortFunc(devices, func(a, d Device) int {
		if a.Online != d.Online {
			if a.Online {
				return -1
			}
			return 1
		}
		return strings.Compare(a.Name, d.Name)
	})
	writeJSON(w, 200, devices)
}

// account returns the signed-in account: name, session expiry and how many
// devices are bound out of the limit.
func (b *broker) account(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	devices, err := b.config.Accounts.knownDevices(id.User)
	if err != nil {
		accountError(w, 503, "无法读取账号信息")
		return
	}
	status := b.config.Accounts.twoFactorStatus(id.User)
	writeJSON(w, 200, map[string]any{
		"user": id.User, "expires": id.Expires, "devices": len(devices), "deviceLimit": MaxAccountDevices,
		"twoFactor": status.Enabled, "recoveryRemaining": status.RecoveryRemaining, "admin": b.isAdmin(id.User),
		"wallpaperUploadEnabled": b.config.Accounts.wallpaperUploadAllowed(),
	})
}

func (b *broker) renameAccountDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	device := r.PathValue("id")
	var input struct {
		Name string `json:"name"`
	}
	if !deviceRule.MatchString(device) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	name := strings.TrimSpace(input.Name)
	if !validDeviceName(name) {
		accountError(w, 400, "设备名称需为 1–48 个字符")
		return
	}
	switch err := b.config.Accounts.renameDevice(id.User, device, name); {
	case errors.Is(err, errDeviceNotFound):
		accountError(w, 404, "设备不存在")
	case err != nil:
		accountError(w, 503, "无法修改设备名称")
	default:
		b.devicesChanged(id.User)
		w.WriteHeader(http.StatusNoContent)
	}
}

// disconnectDevice ends the session a device on the account is serving
// ("断开远控"); its app then accepts sessions again.
func (b *broker) disconnectDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	device := r.PathValue("id")
	if !deviceRule.MatchString(device) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	b.mu.Lock()
	if b.lanBusyLocked(id.User + "/" + device) {
		b.mu.Unlock()
		accountError(w, 409, "设备正在局域网中使用，请在被控电脑上断开")
		return
	}
	b.disconnectHostLocked(id.User, device)
	b.mu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

// disconnectHostLocked ends the session the device's host connection is
// serving, if any. Call with b.mu held.
func (b *broker) disconnectHostLocked(user, device string) bool {
	baseKey := user + "/" + device
	stopped := false
	if display := b.devices[baseKey+displayKeySuffix]; display != nil {
		display.stopPresence()
		stopped = true
	}
	if entry := b.devices[baseKey+hostKeySuffix]; entry != nil && entry.busy {
		entry.replacement = nil
		entry.takenOver = true
		if entry.resident {
			entry.resetting = true
			if entry.cancelPair != nil {
				entry.cancelPair(endCause(sigproto.ErrHostClosed))
			}
		} else {
			entry.stopPresence()
		}
		return true
	}
	return stopped
}

// takeOverDevice only arms the next authenticated join on supported hosts.
// Legacy hosts and display leases still use the original reset barrier.
func (b *broker) takeOverDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	device := r.PathValue("id")
	if !deviceRule.MatchString(device) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	baseKey := id.User + "/" + device
	key := baseKey + hostKeySuffix
	displayKey := baseKey + displayKeySuffix
	b.mu.Lock()
	entry := b.devices[key]
	display := b.devices[displayKey]
	presence := b.devices[baseKey]
	if b.lanBusyLocked(baseKey) {
		b.mu.Unlock()
		accountError(w, 409, "设备正在局域网中使用，无法通过账号接管")
		return
	}
	if entry == nil && display == nil && !presence.awaitingHost() {
		b.mu.Unlock()
		accountError(w, 409, "对方尚未开启同账号控制")
		return
	}
	if entry != nil && entry.busy && (entry.takeoverApproval || presence != nil && presence.takeoverApproval) {
		err := b.armTakeoverLocked(entry, presence, id, device)
		b.mu.Unlock()
		if err != nil {
			accountError(w, 409, err.Error())
			return
		}
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if lease, active := b.activeTakeoverLocked(baseKey); active && lease.viewer != nil {
		b.mu.Unlock()
		accountError(w, 409, errAccountHostBusy.Error())
		return
	}
	b.takeovers[baseKey] = takeoverLease{
		user:   id.User,
		key:    id.key,
		device: id.Device,
		until:  time.Now().Add(takeoverLeaseTTL),
	}
	if display != nil {
		display.stopPresence()
	}
	if entry != nil && !entry.busy && !entry.resetting && display == nil {
		b.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
		return
	}
	wasResident := entry != nil && entry.resident
	wasBusy := entry != nil && entry.busy
	if wasBusy {
		entry.endForTakeoverLocked()
	}
	watch := &watcher{owner: id, changed: make(chan struct{}, 1), stop: func() {}}
	b.watchers[watch] = struct{}{}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		delete(b.watchers, watch)
		b.mu.Unlock()
	}()
	timer := time.NewTimer(10 * time.Second)
	defer timer.Stop()
	for {
		b.mu.Lock()
		next := b.devices[key]
		disp := b.devices[displayKey]
		ready := disp == nil && next != nil && !next.busy && !next.resetting && (!wasBusy || wasResident || next != entry)
		b.mu.Unlock()
		if ready {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-timer.C:
			accountError(w, 504, "设备未能及时重新就绪，请稍后再试")
			return
		case <-watch.changed:
		}
	}
}

// removeAccountDevice unbinds a device: its sessions end and, if it is
// online, its connection (and any remote session through it) is closed.
func (b *broker) removeAccountDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	device := r.PathValue("id")
	if !deviceRule.MatchString(device) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	err := b.config.Accounts.removeDevice(id.User, device)
	if err == nil {
		for _, live := range b.devices {
			if live.owner.User == id.User && (live.device.ID == device || live.owner.Device == device) {
				live.stopPresence()
			}
		}
		b.devicesChangedLocked(id.User)
		b.config.Accounts.audit(AuditEvent{Type: "device_remove", User: id.User, IP: b.clientIP(r), Device: device})
	}
	switch {
	case errors.Is(err, errDeviceNotFound):
		accountError(w, 404, "设备不存在")
	case err != nil:
		accountError(w, 503, "无法移除设备")
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

func (b *broker) logout(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "登录已失效")
		return
	}
	if err := os.Remove(filepath.Join(b.config.Accounts.directory, "sessions", id.key+".json")); err != nil && !errors.Is(err, os.ErrNotExist) {
		accountError(w, 503, "无法退出")
		return
	}
	// Presence and host connections belong to the account session; logout must not leave a
	// controller-only socket live until the next heartbeat.
	b.mu.Lock()
	for _, entry := range b.devices {
		if entry.owner.key == id.key {
			entry.stopPresence()
		}
	}
	for w := range b.watchers {
		if w.owner.key == id.key {
			w.stop()
		}
	}
	b.mu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}
