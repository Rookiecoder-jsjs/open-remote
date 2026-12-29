// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

// activeSession is a remote session in progress, listed on /admin.
type activeSession struct {
	sessionSources
	pathView
	metrics       *pathState
	ID            string `json:"id"`
	Mode          string `json:"mode"`
	Kind          string `json:"kind"` // account, assist or code
	HostUser      string `json:"hostUser,omitempty"`
	HostDevice    string `json:"hostDevice,omitempty"`
	HostName      string `json:"hostName,omitempty"`
	HostVersion   string `json:"hostVersion,omitempty"`
	HostBuild     string `json:"hostBuild,omitempty"`
	ViewerUser    string `json:"viewerUser,omitempty"`
	ViewerDevice  string `json:"viewerDevice,omitempty"`
	ViewerName    string `json:"viewerName,omitempty"`
	ViewerVersion string `json:"viewerVersion,omitempty"`
	ViewerBuild   string `json:"viewerBuild,omitempty"`
	Started       int64  `json:"started"`
	cancel        context.CancelFunc
}

type deviceSoftwareInfo struct {
	version  string
	build    string
	protocol int
}

type clientVersionCount struct {
	Version string `json:"version"`
	Count   int    `json:"count"`
}

func cleanDeviceSoftware(device Device) deviceSoftwareInfo {
	if !validAppVersion(device.AppVersion) {
		return deviceSoftwareInfo{}
	}
	info := deviceSoftwareInfo{version: device.AppVersion}
	if appBuildPattern.MatchString(device.AppBuild) {
		info.build = device.AppBuild
	}
	if device.Protocol > 0 && device.Protocol <= 65535 {
		info.protocol = device.Protocol
	}
	return info
}

func formatClientVersion(version, build string) string {
	if version == "" {
		return ""
	}
	if build == "" {
		return version
	}
	return version + " (" + build + ")"
}

func compareAppVersion(a, b string) int {
	if a == b {
		return 0
	}
	if !validAppVersion(a) {
		return -1
	}
	if !validAppVersion(b) {
		return 1
	}
	if versionBelow(a, b) {
		return -1
	}
	return 1
}

// liveDeviceSoftwareLocked reads a live device's reported version under b.mu.
func (b *broker) liveDeviceSoftwareLocked(user, deviceID, ownerKey string) deviceSoftwareInfo {
	if user == "" || !deviceRule.MatchString(deviceID) {
		return deviceSoftwareInfo{}
	}
	base := user + "/" + deviceID
	for _, suffix := range []string{"", hostKeySuffix} {
		entry := b.devices[base+suffix]
		if entry == nil {
			continue
		}
		if b.config.Accounts != nil && !b.config.Accounts.alive(entry.owner) {
			continue
		}
		if ownerKey != "" && entry.owner.key != ownerKey {
			continue
		}
		if info := cleanDeviceSoftware(entry.device); info.version != "" {
			return info
		}
	}
	return deviceSoftwareInfo{}
}

// deviceSoftware returns a bound device's live reported version, falling back
// to its last stored device record.
func (b *broker) deviceSoftware(user, deviceID, ownerKey string) deviceSoftwareInfo {
	if user == "" || !deviceRule.MatchString(deviceID) {
		return deviceSoftwareInfo{}
	}
	b.mu.Lock()
	info := b.liveDeviceSoftwareLocked(user, deviceID, ownerKey)
	b.mu.Unlock()
	if info.version != "" || b.config.Accounts == nil {
		return info
	}
	if stored, err := b.config.Accounts.boundDevice(user, deviceID); err == nil {
		return cleanDeviceSoftware(stored)
	}
	return deviceSoftwareInfo{}
}

// trackSession lists a connected session until the returned func runs, and
// writes its start and end (with duration) to the audit log.
func (b *broker) trackSession(request joinRequest, mode string, cancel context.CancelFunc) func(string, uint64) {
	id, err := randomHex(8)
	if err != nil {
		return func(string, uint64) {}
	}
	if request.metrics == nil {
		request.metrics = &pathState{}
	}
	request.metrics.started = time.Now()
	session := &activeSession{sessionSources: request.sessionSources, metrics: request.metrics, ID: id, Mode: mode, Kind: "code", HostUser: request.hostUser, HostDevice: request.hostDeviceID,
		HostName: request.hostName, ViewerDevice: request.source, Started: time.Now().Unix(), cancel: cancel}
	session.Kind = sessionKind(request)
	session.ViewerUser = request.viewerIdentity.User
	if session.ViewerUser == "" {
		session.ViewerUser = request.requesterUser
	}
	if request.requester != nil {
		session.ViewerName = request.requester.Name
	}
	if !deviceRule.MatchString(session.ViewerDevice) {
		session.ViewerDevice = ""
	}
	// TODO: report client versions for Web (/api/account/events, join) and pairing-code (/api/host, /api/controller) clients.
	if hostSW := b.deviceSoftware(session.HostUser, session.HostDevice, ""); hostSW.version != "" {
		session.HostVersion, session.HostBuild = hostSW.version, hostSW.build
	}
	if viewerSW := b.deviceSoftware(request.viewerIdentity.User, request.viewerIdentity.Device, request.viewerIdentity.key); viewerSW.version != "" {
		session.ViewerVersion, session.ViewerBuild = viewerSW.version, viewerSW.build
	}
	b.mu.Lock()
	b.sessions[id] = session
	b.mu.Unlock()
	detail := session.Kind + " · " + mode
	b.config.Accounts.audit(AuditEvent{sessionSources: request.sessionSources, Type: "session_start", User: session.HostUser, Actor: session.ViewerUser, Device: session.HostDevice, Detail: detail})
	return func(reason string, restarts uint64) {
		duration := time.Now().Unix() - session.Started
		b.mu.Lock()
		attrs := session.metrics.end(time.Now())
		delete(b.sessions, id)
		b.mu.Unlock()
		logAttrs := []any{"ev", "session_end", "sid", id, "kind", session.Kind, "mode", mode, "durationSec", duration, "reason", reason, "restarts", restarts}
		if v := formatClientVersion(session.HostVersion, session.HostBuild); v != "" {
			logAttrs = append(logAttrs, "hostVersion", v)
		}
		if v := formatClientVersion(session.ViewerVersion, session.ViewerBuild); v != "" {
			logAttrs = append(logAttrs, "viewerVersion", v)
		}
		b.logger().Info("session_end", append(logAttrs, attrs...)...)
		b.config.Accounts.audit(AuditEvent{sessionSources: session.sessionSources, Type: "session_end", User: session.HostUser, Actor: session.ViewerUser, Device: session.HostDevice,
			Detail: detail, Duration: duration, Reason: reason})
	}
}

func (b *broker) isAdmin(user string) bool {
	return user != "" && slices.Contains(b.config.AdminEmails, user)
}

// ParseAdminEmails reads OPENREMOTE_ADMIN_EMAILS (comma separated).
func ParseAdminEmails(raw string) []string {
	var emails []string
	for _, part := range strings.Split(raw, ",") {
		if email := canonicalUser(part); validEmail(email) && !slices.Contains(emails, email) {
			emails = append(emails, email)
		}
	}
	return emails
}

// Only a password login may replace two-factor sign-in, and only if neither
// the server nor the administrator's account requires a second factor.
func (b *broker) adminHandler(handle func(http.ResponseWriter, *http.Request, identity)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if b.config.Accounts == nil {
			accountError(w, 404, "服务器未启用账号功能")
			return
		}
		id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
		if !ok {
			writeJSON(w, 401, map[string]string{"error": "请重新登录", "code": "unauthenticated"})
			return
		}
		if !b.isAdmin(id.User) {
			writeJSON(w, 403, map[string]string{"error": "此账号不是管理员", "code": "not_admin"})
			return
		}
		if !id.twoFactorEnabled && b.config.AdminWithout2FA {
			if !id.PasswordLogin {
				writeJSON(w, 403, map[string]string{"error": "请使用管理员密码重新登录管理后台。", "code": "admin_password_required"})
				return
			}
		} else if !id.twoFactorEnabled || !id.Verified2FA {
			writeJSON(w, 403, map[string]string{"error": "请使用密码和两步验证码重新登录管理后台。尚未开启两步验证时，请先在 OpenRemote 的「账号与安全」中开启。", "code": "admin_2fa_required"})
			return
		}
		handle(w, r, id)
	}
}

func (b *broker) registerAdmin(mux *http.ServeMux) {
	assets, _ := fs.Sub(webFiles, "web")
	page := func(w http.ResponseWriter, r *http.Request) { http.ServeFileFS(w, r, assets, "admin.html") }
	mux.HandleFunc("GET /admin", page)
	mux.HandleFunc("GET /admin/{$}", page)
	for _, name := range []string{"admin.css", "admin-sort.js", "admin.js"} {
		mux.HandleFunc("GET /admin/"+name, func(w http.ResponseWriter, r *http.Request) { http.ServeFileFS(w, r, assets, name) })
	}
	mux.HandleFunc("GET /admin/api/me", b.adminHandler(func(w http.ResponseWriter, _ *http.Request, id identity) {
		writeJSON(w, 200, map[string]any{"user": id.User, "auditDays": b.config.Accounts.retentionDays()})
	}))
	mux.HandleFunc("GET /admin/api/overview", b.adminHandler(b.adminOverview))
	mux.HandleFunc("POST /admin/api/update-check", b.adminHandler(b.adminUpdateCheck))
	mux.HandleFunc("GET /admin/api/config", b.adminHandler(b.adminConfig))
	mux.HandleFunc("PUT /admin/api/config/registration", b.adminHandler(b.adminRegistration))
	mux.HandleFunc("PUT /admin/api/config/wallpaper-upload", b.adminHandler(b.adminWallpaperUpload))
	mux.HandleFunc("PUT /admin/api/config/relay-policy", b.adminHandler(b.adminRelayPolicy))
	mux.HandleFunc("GET /admin/api/accounts", b.adminHandler(b.adminAccounts))
	mux.HandleFunc("POST /admin/api/accounts", b.adminHandler(b.adminCreateAccount))
	mux.HandleFunc("DELETE /admin/api/accounts/{email}", b.adminHandler(b.adminDeleteAccount))
	mux.HandleFunc("DELETE /admin/api/accounts/{email}/invitation", b.adminHandler(b.adminDeleteAccount))
	mux.HandleFunc("POST /admin/api/accounts/{email}/{action}", b.adminHandler(b.adminAccountAction))
	mux.HandleFunc("GET /admin/api/devices", b.adminHandler(b.adminDevices))
	mux.HandleFunc("POST /admin/api/devices/{email}/{id}/kick", b.adminHandler(b.adminKickDevice))
	mux.HandleFunc("DELETE /admin/api/devices/{email}/{id}", b.adminHandler(b.adminRemoveDevice))
	mux.HandleFunc("GET /admin/api/sessions", b.adminHandler(b.adminSessions))
	mux.HandleFunc("DELETE /admin/api/sessions/{id}", b.adminHandler(b.adminEndSession))
	mux.HandleFunc("GET /admin/api/notifications", b.adminHandler(b.adminNotifications))
	mux.HandleFunc("POST /admin/api/notifications", b.adminHandler(b.adminCreateNotification))
	mux.HandleFunc("DELETE /admin/api/notifications/{id}", b.adminHandler(b.adminDeleteNotification))
	mux.HandleFunc("GET /admin/api/events", b.adminHandler(b.adminEvents))
}

// accountUsers lists every account email in the store.
func (s *AccountStore) accountUsers() ([]string, map[string]credentialRecord, error) {
	entries, err := os.ReadDir(filepath.Join(s.directory, "users"))
	if err != nil {
		return nil, nil, err
	}
	users := []string{}
	records := map[string]credentialRecord{}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".json") || strings.HasPrefix(name, ".") {
			continue
		}
		var record credentialRecord
		if readJSON(filepath.Join(s.directory, "users", name), &record) != nil || !validEmail(record.Email) {
			continue
		}
		users = append(users, record.Email)
		records[record.Email] = record
	}
	slices.Sort(users)
	return users, records, nil
}

// onlineDevicesLocked maps "user/id" of every live device to true.
func (b *broker) onlineDevicesLocked() map[string]bool {
	online := map[string]bool{}
	for key, entry := range b.devices {
		base := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(key, hostKeySuffix), filesKeySuffix), terminalKeySuffix), displayKeySuffix)
		if b.config.Accounts.alive(entry.owner) {
			online[base] = true
		}
	}
	return online
}

func (b *broker) adminOverview(w http.ResponseWriter, _ *http.Request, _ identity) {
	accountCount, err := b.config.Accounts.countAccounts()
	if err != nil {
		accountError(w, 503, "无法读取账号")
		return
	}
	b.mu.Lock()
	onlineMap := b.onlineDevicesLocked()
	onlineUsers := make(map[string]struct{}, len(onlineMap))
	onlineVersions := make(map[string]string, len(onlineMap))
	for key := range onlineMap {
		if user, deviceID, ok := strings.Cut(key, "/"); ok {
			onlineUsers[user] = struct{}{}
			onlineVersions[key] = b.liveDeviceSoftwareLocked(user, deviceID, "").version
		}
	}
	online := len(onlineMap)
	sessions := len(b.sessions)
	paths := b.overviewPaths(time.Now())
	b.mu.Unlock()
	versionTotals := map[string]int{}
	for key, version := range onlineVersions {
		if version == "" {
			if user, deviceID, ok := strings.Cut(key, "/"); ok {
				if stored, err := b.config.Accounts.boundDevice(user, deviceID); err == nil {
					version = cleanDeviceSoftware(stored).version
				}
			}
		}
		versionTotals[version]++
	}
	clientVersions := make([]clientVersionCount, 0, len(versionTotals))
	for version, count := range versionTotals {
		clientVersions = append(clientVersions, clientVersionCount{Version: version, Count: count})
	}
	slices.SortFunc(clientVersions, func(a, c clientVersionCount) int {
		return -compareAppVersion(a.Version, c.Version)
	})
	writeJSON(w, 200, map[string]any{
		"accounts": accountCount, "accountLimit": b.config.Accounts.maxAccounts,
		"onlineUsers": len(onlineUsers), "onlineDevices": online,
		"connections": len(b.connections), "connectionLimit": cap(b.connections),
		"activeSessions": sessions, "paths": paths,
		"started": b.started.Unix(), "uptime": int64(time.Since(b.started) / time.Second),
		"turn": len(b.turnURLs()) > 0, "relayPolicyMode": b.effectiveRelayMode(), "smtp": b.smtpMode(),
		"serverVersion": b.config.Compatibility.ServerVersion, "clientVersions": clientVersions,
		"serverUpdate": b.serverUpdates.snapshot(),
	})
}

func (b *broker) adminUpdateCheck(w http.ResponseWriter, r *http.Request, _ identity) {
	writeJSON(w, 200, b.serverUpdates.checkNow(r.Context()))
}

func (b *broker) turnURLs() []string {
	urls := []string{}
	if b.config.IssueICE == nil {
		return urls
	}
	for _, server := range b.config.IssueICE(time.Now().Add(time.Hour)) {
		for _, raw := range server.URLs {
			lower := strings.ToLower(raw)
			if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
				urls = append(urls, raw)
			}
		}
	}
	return urls
}

func (b *broker) stunURLs() []string {
	urls := []string{}
	if b.config.IssueICE == nil {
		return urls
	}
	for _, server := range b.config.IssueICE(time.Now().Add(time.Hour)) {
		for _, raw := range server.URLs {
			if strings.HasPrefix(strings.ToLower(raw), "stun:") {
				urls = append(urls, raw)
			}
		}
	}
	return urls
}

// smtpMode is "smtp", "log" (codes printed to the server log) or "none".
func (b *broker) smtpMode() string {
	switch b.config.Mailer.(type) {
	case nil:
		return "none"
	case *logMailer, logMailer:
		return "log"
	default:
		return "smtp"
	}
}

func (b *broker) adminConfig(w http.ResponseWriter, _ *http.Request, _ identity) {
	c := b.config.Compatibility
	writeJSON(w, 200, map[string]any{
		"serverVersion": c.ServerVersion, "serverUpdate": b.serverUpdates.snapshot(), "minimumController": c.MinimumController, "minimumHost": c.MinimumHost, "forceHostUpdate": c.ForceHostUpdate,
		"relayOnly": b.config.RelayOnly, "relayDisabled": b.config.RelayDisabled, "adminRequire2FA": !b.config.AdminWithout2FA, "relayVideoBitrate": b.config.RelayVideoBitrate,
		"maxSession": int64(b.config.MaxSession / time.Second), "turnURLs": b.turnURLs(), "stunURLs": b.stunURLs(),
		"smtp": b.smtpMode(), "accountLimit": b.config.Accounts.maxAccounts, "deviceLimit": MaxAccountDevices,
		"wallpaperUploadEnabled": b.config.Accounts.wallpaperUploadAllowed(),
		"registrationEnabled":    b.config.Accounts.registrationAllowed(),
		"relayPolicy":            b.config.Accounts.RelayPolicy(),
		"admins":                 b.config.AdminEmails, "flutterWeb": b.config.FlutterWebDirectory != "", "hostKey": b.config.HostKey != "",
	})
}

func (b *broker) adminRegistration(w http.ResponseWriter, r *http.Request, admin identity) {
	var input struct {
		Enabled *bool `json:"enabled"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	if input.Enabled == nil {
		accountError(w, 400, "请指定是否允许新用户注册")
		return
	}
	store := b.config.Accounts
	if err := store.setRegistrationEnabled(*input.Enabled); err != nil {
		accountError(w, 503, "无法保存注册设置")
		return
	}
	if !*input.Enabled {
		b.emailCodes.invalidate("")
	}
	store.audit(AuditEvent{Type: "admin_registration", Actor: admin.User, IP: b.clientIP(r), Detail: strconv.FormatBool(*input.Enabled)})
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) adminWallpaperUpload(w http.ResponseWriter, r *http.Request, admin identity) {
	var input struct {
		Enabled *bool `json:"enabled"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	if input.Enabled == nil {
		accountError(w, 400, "请指定是否允许上传壁纸")
		return
	}
	store := b.config.Accounts
	if err := store.setWallpaperUploads(*input.Enabled); err != nil {
		accountError(w, 503, "无法保存壁纸上传设置")
		return
	}
	store.audit(AuditEvent{Type: "admin_wallpaper_upload", Actor: admin.User, IP: b.clientIP(r), Detail: strconv.FormatBool(*input.Enabled)})
	w.WriteHeader(http.StatusNoContent)
}

type adminAccount struct {
	RegistrationIP string `json:"registrationIp,omitempty"`
	LastLoginIP    string `json:"lastLoginIp,omitempty"`
	Email          string `json:"email"`
	CreatedAt      int64  `json:"createdAt"`
	LastLogin      int64  `json:"lastLogin"`
	Devices        int    `json:"devices"`
	Online         int    `json:"online"`
	TwoFactor      bool   `json:"twoFactor"`
	Disabled       bool   `json:"disabled"`
	Locked         int64  `json:"lockedUntil,omitempty"`
	Admin          bool   `json:"admin"`
	Invited        bool   `json:"invited,omitempty"`
	Deleting       bool   `json:"deleting,omitempty"`
}

var (
	accountSortFields = []string{"email", "createdAt", "registrationIp", "lastLogin", "lastLoginIp", "devices", "online", "twoFactor", "status"}
	deviceSortFields  = []string{"name", "platform", "appVersion", "user", "status", "connectionIp", "connectedAt", "lastSeen"}
)

func (b *broker) adminAccounts(w http.ResponseWriter, r *http.Request, _ identity) {
	page, ok := parseAdminPageQuery(r, accountSortFields)
	if !ok {
		accountError(w, 400, "排序字段或方向无效")
		return
	}
	q := queryValues(r)
	search := strings.ToLower(strings.TrimSpace(q.Get("q")))
	status := strings.TrimSpace(q.Get("status"))
	switch status {
	case "", "online", "disabled", "locked", "invited":
	default:
		accountError(w, 400, "状态筛选无效")
		return
	}
	snap, err := b.loadAdminSnapshot()
	if err != nil {
		accountError(w, 503, "无法读取账号")
		return
	}
	b.mu.Lock()
	online := b.onlineDevicesLocked()
	b.mu.Unlock()
	onlineByUser := make(map[string]int, len(online))
	for _, dev := range snap.devices {
		if online[dev.user+"/"+dev.id] {
			onlineByUser[dev.user]++
		}
	}
	now := time.Now().Unix()
	list := make([]adminAccount, 0, len(snap.accounts))
	for _, rec := range snap.accounts {
		account := adminAccount{
			RegistrationIP: rec.registrationIP, LastLoginIP: rec.lastLoginIP,
			Email: rec.email, CreatedAt: rec.createdAt, LastLogin: rec.lastLogin,
			Devices: rec.devices, Online: onlineByUser[rec.email],
			TwoFactor: rec.twoFactor, Disabled: rec.disabled, Invited: rec.invited, Deleting: rec.deleting, Admin: b.isAdmin(rec.email),
		}
		if rec.lockedUntil > now {
			account.Locked = rec.lockedUntil
		}
		if search != "" &&
			!strings.Contains(account.Email, search) &&
			!strings.Contains(strings.ToLower(account.RegistrationIP), search) &&
			!strings.Contains(strings.ToLower(account.LastLoginIP), search) {
			continue
		}
		switch status {
		case "online":
			if account.Online == 0 {
				continue
			}
		case "disabled":
			if !account.Disabled {
				continue
			}
		case "locked":
			if account.Locked <= now {
				continue
			}
		case "invited":
			if !account.Invited {
				continue
			}
		}
		list = append(list, account)
	}
	if page.sort != "" {
		desc := page.order == "desc"
		statusRank := func(a adminAccount) int64 {
			if a.Deleting {
				return 0
			}
			if a.Invited {
				return 1
			}
			if a.Disabled {
				return 2
			}
			if a.Locked > now {
				return 3
			}
			return 4
		}
		slices.SortStableFunc(list, func(a, c adminAccount) int {
			switch page.sort {
			case "email":
				return compareOptionalText(a.Email, c.Email, desc)
			case "createdAt":
				return compareOptionalInt64(a.CreatedAt, c.CreatedAt, true, desc)
			case "registrationIp":
				return compareOptionalIP(a.RegistrationIP, c.RegistrationIP, desc)
			case "lastLogin":
				return compareOptionalInt64(a.LastLogin, c.LastLogin, true, desc)
			case "lastLoginIp":
				return compareOptionalIP(a.LastLoginIP, c.LastLoginIP, desc)
			case "devices":
				return compareOptionalInt64(int64(a.Devices), int64(c.Devices), false, desc)
			case "online":
				return compareOptionalInt64(int64(a.Online), int64(c.Online), false, desc)
			case "twoFactor":
				av, cv := int64(0), int64(0)
				if a.TwoFactor {
					av = 1
				}
				if c.TwoFactor {
					cv = 1
				}
				return compareOptionalInt64(av, cv, false, desc)
			case "status":
				return compareOptionalInt64(statusRank(a), statusRank(c), false, desc)
			default:
				return 0
			}
		})
	}
	if !page.paged {
		writeJSON(w, 200, list)
		return
	}
	paged := slicePage(list, page.offset, page.limit)
	writeJSON(w, 200, map[string]any{
		"accounts": paged, "total": len(list), "offset": page.offset, "limit": page.limit,
	})
}

func (b *broker) adminCreateAccount(w http.ResponseWriter, r *http.Request, admin identity) {
	var input struct {
		Email string `json:"email"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	b.inviteAccount(w, r, admin, canonicalUser(input.Email), false)
}

func (b *broker) inviteAccount(w http.ResponseWriter, r *http.Request, admin identity, user string, resend bool) {
	if !validEmail(user) {
		accountError(w, 400, "请输入有效的邮箱地址")
		return
	}
	if b.isAdmin(user) {
		accountError(w, 409, "管理员邮箱不能用于创建普通账号")
		return
	}
	mailer, ok := b.config.Mailer.(invitationMailer)
	if !ok {
		accountError(w, 503, "请先配置 SMTP 邮件服务，再发送账号邀请")
		return
	}
	if !b.admit("email_code", b.requestIP(r)) {
		accountError(w, 429, "请求过多，请稍后再试")
		return
	}
	store := b.config.Accounts
	var version string
	if resend {
		record, err := store.readRecord(user)
		if err != nil || !record.Invited || record.Deleting || record.Disabled {
			accountError(w, 409, "仅待验证账号可重发邀请")
			return
		}
		version = record.SessionVersion
	} else {
		var err error
		version, err = store.reserveInvitation(user)
		if err != nil {
			createAccountError(w, err)
			return
		}
	}
	code, err := b.inviteCodes.beginSend(user, time.Now())
	if err == nil {
		err = mailer.SendInvitation(r.Context(), user, code, emailCodeTTL)
		// SMTP may finish after a revocation or activation. Only issue the
		// code for the original, still-pending reservation.
		store.mu.Lock()
		current, readErr := store.readRecord(user)
		pending := readErr == nil && current.Invited && !current.Disabled && current.SessionVersion == version
		_, finishErr := b.inviteCodes.finishSend(user, code, time.Now(), err == nil && pending)
		store.mu.Unlock()
		if !pending && (readErr == nil || errors.Is(readErr, os.ErrNotExist)) {
			accountError(w, 409, "账号状态已更新，请刷新列表后重试")
			return
		}
		if err == nil {
			err = errors.Join(readErr, finishErr)
		}
	}
	if err != nil {
		if !resend && store.discardInvitation(user, version) != nil {
			accountError(w, 503, "邀请发送失败，请刷新账号列表后重试")
			return
		}
		if errors.Is(err, errEmailCodeRate) {
			accountError(w, 429, err.Error())
			return
		}
		accountError(w, 503, "邀请发送失败，请检查邮件配置后重试")
		return
	}
	kind := "admin_create_account"
	if resend {
		kind = "admin_resend_invitation"
	}
	store.audit(AuditEvent{Type: kind, User: user, Actor: admin.User, IP: b.clientIP(r)})
	b.invalidateAdminCache()
	if resend {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"email": user})
}

func (b *broker) adminDeleteAccount(w http.ResponseWriter, r *http.Request, admin identity) {
	user := canonicalUser(r.PathValue("email"))
	if !validEmail(user) {
		accountError(w, 400, "邮箱无效")
		return
	}
	if b.isAdmin(user) {
		accountError(w, 409, "不能删除管理员账号，请先在服务器配置中移除其管理员身份")
		return
	}
	store := b.config.Accounts
	store.deleteMu.Lock()
	defer store.deleteMu.Unlock()
	invitation := strings.HasSuffix(r.URL.Path, "/invitation")
	stateChanged := errors.New("账号状态已更新，请刷新列表后重新确认")
	err := store.updateRecord(user, func(record *credentialRecord) error {
		if record.Invited != invitation {
			return stateChanged
		}
		record.Disabled, record.Deleting = true, true
		return nil
	})
	if errors.Is(err, stateChanged) {
		accountError(w, 409, err.Error())
		return
	}
	if errors.Is(err, os.ErrNotExist) {
		accountError(w, 404, "账号不存在")
		return
	}
	// A previous attempt may already have marked the account for deletion.
	if err != nil && !errors.Is(err, errDeletionPending) {
		accountError(w, 503, "无法开始删除账号")
		return
	}
	b.disconnectDeletedAccount(user)
	event := AuditEvent{Type: "admin_delete_account", User: user, Actor: admin.User, IP: b.clientIP(r)}
	if invitation {
		event.Type = "admin_revoke_invitation"
	}
	if err := store.purgeAccount(user); err != nil {
		b.invalidateAdminCache()
		event.Type = "admin_delete_failed"
		store.audit(event)
		accountError(w, 503, "账号已停用，部分数据未清理，请重试删除")
		return
	}
	b.invalidateAdminCache()
	store.audit(event)
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) disconnectDeletedAccount(user string) {
	b.emailCodes.invalidate(user)
	b.resetCodes.invalidate(user)
	b.inviteCodes.invalidate(user)
	b.qrMu.Lock()
	for code, req := range b.qrRequests {
		if req.owner.User == user {
			delete(b.qrRequests, code)
		}
	}
	b.qrMu.Unlock()

	b.mu.Lock()
	defer b.mu.Unlock()
	b.stopUserLocked(user)
	for _, session := range b.sessions {
		if session.HostUser == user || session.ViewerUser == user {
			session.cancel()
		}
	}
	for id, tunnel := range b.toolTunnels {
		if tunnel.owner.User == user || tunnel.host.User == user {
			b.removeToolTunnelLocked(id)
		}
	}
	for key := range b.appCatalogs {
		if strings.HasPrefix(key, user+"/") {
			delete(b.appCatalogs, key)
		}
	}
	for key := range b.deviceUpdates {
		if strings.HasPrefix(key, user+"/") {
			delete(b.deviceUpdates, key)
		}
	}
	for key, lease := range b.takeovers {
		if lease.user == user {
			delete(b.takeovers, key)
		}
	}
}

func (b *broker) adminRelayPolicy(w http.ResponseWriter, r *http.Request, admin identity) {
	store := b.config.Accounts
	if store == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	var body RelayPolicy
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10))
	decoder.DisallowUnknownFields()
	control := http.NewResponseController(w)
	_ = control.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer control.SetReadDeadline(time.Time{})
	if decoder.Decode(&body) != nil || decoder.Decode(new(json.RawMessage)) != io.EOF {
		accountError(w, 400, "请求格式无效")
		return
	}
	saved, err := store.SetRelayPolicy(body)
	if err != nil {
		if errors.Is(err, errInvalidRelayPolicy) {
			accountError(w, 400, strings.TrimPrefix(err.Error(), errInvalidRelayPolicy.Error()+": "))
			return
		}
		accountError(w, 503, "无法保存中继策略")
		return
	}
	store.audit(AuditEvent{Type: "admin_relay_policy", Actor: admin.User, IP: b.clientIP(r), Detail: fmt.Sprintf("mode=%s accounts=%d", saved.Mode, len(saved.Users))})
	writeJSON(w, 200, saved)
}

// stopUserLocked closes every live connection and watcher of the account.
func (b *broker) stopUserLocked(user string) {
	for _, entry := range b.devices {
		if entry.owner.User == user {
			entry.stopPresence()
		}
	}
	for watcher := range b.watchers {
		if watcher.owner.User == user {
			watcher.stop()
		}
	}
}

func (b *broker) adminAccountAction(w http.ResponseWriter, r *http.Request, admin identity) {
	store := b.config.Accounts
	user := canonicalUser(r.PathValue("email"))
	action := r.PathValue("action")
	if !validEmail(user) {
		accountError(w, 400, "邮箱无效")
		return
	}
	record, err := store.readRecord(user)
	if err != nil {
		accountError(w, 404, "账号不存在")
		return
	}
	if record.Deleting || record.Invited && action != "resend-invitation" {
		accountError(w, 409, "账号状态已更新，请刷新列表后重试")
		return
	}
	if user == admin.User && action != "enable" {
		accountError(w, 409, "不能对当前登录的管理员账号执行此操作")
		return
	}
	var event string
	switch action {
	case "resend-invitation":
		b.inviteAccount(w, r, admin, user, true)
		return
	case "disable":
		err, event = store.setDisabled(user, true), "admin_disable"
	case "enable":
		err, event = store.setDisabled(user, false), "admin_enable"
	case "logout":
		err, event = store.revokeSessions(user), "admin_logout"
	case "reset-2fa":
		err, event = store.resetTwoFactor(user), "admin_reset_2fa"
	case "unlock":
		err, event = store.updateRecord(user, func(record *credentialRecord) error {
			record.FailedAttempts, record.LockedUntil = 0, 0
			return nil
		}), "admin_unlock"
	default:
		accountError(w, 404, "未知操作")
		return
	}
	if err != nil {
		accountError(w, 503, "操作失败")
		return
	}
	if action != "enable" && action != "unlock" {
		b.mu.Lock()
		b.stopUserLocked(user)
		b.mu.Unlock()
	}
	b.invalidateAdminCache()
	store.audit(AuditEvent{Type: event, User: user, Actor: admin.User, IP: b.clientIP(r)})
	if action == "reset-2fa" {
		store.audit(AuditEvent{Type: "2fa_reset", User: user, Actor: admin.User, IP: b.clientIP(r)})
	}
	w.WriteHeader(http.StatusNoContent)
}

type adminDevice struct {
	deviceSource
	User       string `json:"user"`
	ID         string `json:"id"`
	Name       string `json:"name"`
	Platform   string `json:"platform"`
	AppVersion string `json:"appVersion,omitempty"`
	AppBuild   string `json:"appBuild,omitempty"`
	Protocol   int    `json:"protocol,omitempty"`
	Online     bool   `json:"online"`
	Busy       bool   `json:"busy"`
	LastSeen   int64  `json:"lastSeen"`
	AssistID   string `json:"assistId,omitempty"`
}

func (b *broker) adminDevices(w http.ResponseWriter, r *http.Request, _ identity) {
	page, ok := parseAdminPageQuery(r, deviceSortFields)
	if !ok {
		accountError(w, 400, "排序字段或方向无效")
		return
	}
	q := queryValues(r)
	search := strings.ToLower(strings.TrimSpace(q.Get("q")))
	status := strings.TrimSpace(q.Get("status"))
	switch status {
	case "", "online", "busy", "offline":
	default:
		accountError(w, 400, "状态筛选无效")
		return
	}
	platform := strings.ToLower(strings.TrimSpace(q.Get("platform")))
	if platform != "" && !slices.Contains([]string{"macos", "windows", "android", "linux", "ios"}, platform) {
		accountError(w, 400, "平台筛选无效")
		return
	}
	versionFilter := strings.TrimSpace(q.Get("version"))

	store := b.config.Accounts
	b.mu.Lock()
	online := b.onlineDevicesLocked()
	busy := map[string]bool{}
	liveSoftware := map[string]deviceSoftwareInfo{}
	for key, entry := range b.devices {
		if strings.HasSuffix(key, hostKeySuffix) && entry.busy && store.alive(entry.owner) {
			busy[strings.TrimSuffix(key, hostKeySuffix)] = true
		}
		if entry.controllerOnly && store.alive(entry.owner) {
			if info := cleanDeviceSoftware(entry.device); info.version != "" {
				liveSoftware[key] = info
			}
		}
	}
	b.mu.Unlock()

	var candidates []cachedAdminDevice
	if status == "online" || status == "busy" {
		// Fast path: only inspect live devices instead of scanning every offline user on disk.
		keys := online
		if status == "busy" {
			keys = busy
		}
		snap := b.cachedSnapshot()
		candidates = make([]cachedAdminDevice, 0, len(keys))
		for key := range keys {
			if snap != nil {
				if dev, exists := snap.byKey[key]; exists {
					candidates = append(candidates, dev)
					continue
				}
			}
			user, id, cut := strings.Cut(key, "/")
			if !cut || !deviceRule.MatchString(id) {
				continue
			}
			dev, err := store.boundDevice(user, id)
			if err != nil || dev.Platform == "web" {
				continue
			}
			sw := cleanDeviceSoftware(dev)
			candidates = append(candidates, cachedAdminDevice{
				user: user, id: dev.ID, name: dev.Name, platform: dev.Platform,
				appVersion: sw.version, appBuild: sw.build, protocol: sw.protocol,
				lastSeen: dev.LastSeen, assistID: dev.AssistID,
			})
		}
	} else {
		snap, err := b.loadAdminSnapshot()
		if err != nil {
			accountError(w, 503, "无法读取账号")
			return
		}
		candidates = snap.devices
	}

	needAllSources := !page.paged || page.sort == "connectionIp" || page.sort == "connectedAt" || looksLikeIPQuery(search)
	list := make([]adminDevice, 0, len(candidates))
	for _, dev := range candidates {
		key := dev.user + "/" + dev.id
		isOnline := online[key]
		isBusy := busy[key]
		if status == "offline" && isOnline {
			continue
		}
		if status == "online" && !isOnline {
			continue
		}
		if status == "busy" && !isBusy {
			continue
		}
		if platform != "" && dev.platform != platform {
			continue
		}
		sw := liveSoftware[key]
		if sw.version == "" {
			sw = deviceSoftwareInfo{version: dev.appVersion, build: dev.appBuild, protocol: dev.protocol}
		}
		if !versionMatchesFilter(sw.version, versionFilter) {
			continue
		}
		var src deviceSource
		if needAllSources {
			_ = readJSON(store.sourcePath(dev.user, dev.id), &src)
		}
		if search != "" &&
			!strings.Contains(strings.ToLower(dev.name), search) &&
			!strings.Contains(dev.user, search) &&
			!strings.Contains(dev.id, search) &&
			!strings.Contains(strings.ToLower(dev.assistID), search) &&
			!(needAllSources && strings.Contains(strings.ToLower(src.ConnectionIP), search)) {
			continue
		}
		list = append(list, adminDevice{
			deviceSource: src, User: dev.user, ID: dev.id, Name: dev.name, Platform: dev.platform,
			AppVersion: sw.version, AppBuild: sw.build, Protocol: sw.protocol,
			Online: isOnline, Busy: isBusy, LastSeen: dev.lastSeen, AssistID: dev.assistID,
		})
	}

	if page.sort == "" {
		slices.SortStableFunc(list, func(a, c adminDevice) int {
			if a.Online != c.Online {
				if a.Online {
					return -1
				}
				return 1
			}
			if a.LastSeen != c.LastSeen {
				if a.LastSeen > c.LastSeen {
					return -1
				}
				return 1
			}
			if n := strings.Compare(a.User, c.User); n != 0 {
				return n
			}
			return strings.Compare(a.ID, c.ID)
		})
	} else {
		desc := page.order == "desc"
		statusRank := func(d adminDevice) int64 {
			if d.Busy {
				return 0
			}
			if d.Online {
				return 1
			}
			return 2
		}
		slices.SortStableFunc(list, func(a, c adminDevice) int {
			switch page.sort {
			case "name":
				return compareOptionalText(a.Name, c.Name, desc)
			case "platform":
				return compareOptionalText(a.Platform, c.Platform, desc)
			case "appVersion":
				return compareOptionalVersion(a.AppVersion, a.AppBuild, c.AppVersion, c.AppBuild, desc)
			case "user":
				return compareOptionalText(a.User, c.User, desc)
			case "status":
				return compareOptionalInt64(statusRank(a), statusRank(c), false, desc)
			case "connectionIp":
				return compareOptionalIP(a.ConnectionIP, c.ConnectionIP, desc)
			case "connectedAt":
				return compareOptionalInt64(a.ConnectedAt, c.ConnectedAt, true, desc)
			case "lastSeen":
				return compareOptionalInt64(a.LastSeen, c.LastSeen, true, desc)
			default:
				return 0
			}
		})
	}

	if !page.paged {
		writeJSON(w, 200, list)
		return
	}
	paged := slicePage(list, page.offset, page.limit)
	if !needAllSources {
		for i := range paged {
			var src deviceSource
			if readJSON(store.sourcePath(paged[i].User, paged[i].ID), &src) == nil {
				paged[i].deviceSource = src
			}
		}
	}
	writeJSON(w, 200, map[string]any{
		"devices": paged, "total": len(list), "offset": page.offset, "limit": page.limit,
	})
}

func adminDeviceTarget(w http.ResponseWriter, r *http.Request) (string, string, bool) {
	user, device := canonicalUser(r.PathValue("email")), r.PathValue("id")
	if !validEmail(user) || !deviceRule.MatchString(device) {
		accountError(w, 400, "设备无效")
		return "", "", false
	}
	return user, device, true
}

// adminKickDevice closes the device's connections (and any session through
// them); the device's sessions stay valid, so its app reconnects later.
func (b *broker) adminKickDevice(w http.ResponseWriter, r *http.Request, admin identity) {
	user, device, ok := adminDeviceTarget(w, r)
	if !ok {
		return
	}
	kicked := 0
	b.mu.Lock()
	for _, live := range b.devices {
		if live.owner.User == user && (live.device.ID == device || live.owner.Device == device) {
			live.stopPresence()
			kicked++
		}
	}
	b.mu.Unlock()
	if kicked == 0 {
		accountError(w, 409, "设备不在线")
		return
	}
	b.config.Accounts.audit(AuditEvent{Type: "admin_kick_device", User: user, Actor: admin.User, IP: b.clientIP(r), Device: device})
	w.WriteHeader(http.StatusNoContent)
}

// adminRemoveDevice unbinds the device like the account's own delete does.
func (b *broker) adminRemoveDevice(w http.ResponseWriter, r *http.Request, admin identity) {
	user, device, ok := adminDeviceTarget(w, r)
	if !ok {
		return
	}
	b.mu.Lock()
	err := b.config.Accounts.removeDevice(user, device)
	if err == nil {
		for _, live := range b.devices {
			if live.owner.User == user && (live.device.ID == device || live.owner.Device == device) {
				live.stopPresence()
			}
		}
		b.devicesChangedLocked(user)
	}
	b.mu.Unlock()
	switch {
	case errors.Is(err, errDeviceNotFound):
		accountError(w, 404, "设备不存在")
	case err != nil:
		accountError(w, 503, "无法移除设备")
	default:
		b.invalidateAdminCache()
		b.config.Accounts.audit(AuditEvent{Type: "admin_remove_device", User: user, Actor: admin.User, IP: b.clientIP(r), Device: device})
		w.WriteHeader(http.StatusNoContent)
	}
}

func (b *broker) adminSessions(w http.ResponseWriter, r *http.Request, _ identity) {
	ip, ok := ipFilter(r)
	if !ok {
		accountError(w, 400, "IP 格式无效")
		return
	}
	b.mu.Lock()
	list := make([]activeSession, 0, len(b.sessions))
	for _, session := range b.sessions {
		if ip != "" && ip != session.HostIP && ip != session.ViewerIP {
			continue
		}
		item := *session
		if item.metrics != nil {
			item.pathView = item.metrics.view(time.Now())
		}
		list = append(list, item)
	}
	b.mu.Unlock()
	slices.SortFunc(list, func(a, c activeSession) int {
		if a.Started == c.Started {
			return strings.Compare(a.ID, c.ID)
		}
		return int(a.Started - c.Started)
	})
	writeJSON(w, 200, list)
}

// adminEndSession ends a session the same way "断开远控" does for an
// account device (closing its host connection), or by closing the session
// directly when there is no account host (pairing codes).
func (b *broker) adminEndSession(w http.ResponseWriter, r *http.Request, admin identity) {
	id := r.PathValue("id")
	b.mu.Lock()
	session := b.sessions[id]
	if session == nil {
		b.mu.Unlock()
		accountError(w, 404, "会话已结束")
		return
	}
	if session.Kind != "account" || !b.disconnectHostLocked(session.HostUser, session.HostDevice) {
		session.cancel()
	}
	snapshot := *session
	b.mu.Unlock()
	b.config.Accounts.audit(AuditEvent{sessionSources: snapshot.sessionSources, Type: "admin_end_session", User: snapshot.HostUser, Actor: admin.User, IP: b.clientIP(r),
		Device: snapshot.HostDevice, Detail: snapshot.Kind + " · " + snapshot.Mode})
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) adminEvents(w http.ResponseWriter, r *http.Request, _ identity) {
	query := r.URL.Query()
	offset, _ := strconv.Atoi(query.Get("offset"))
	limit, _ := strconv.Atoi(query.Get("limit"))
	if offset < 0 {
		offset = 0
	}
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	ip, ok := ipFilter(r)
	if !ok {
		accountError(w, 400, "IP 格式无效")
		return
	}
	filter := AuditQuery{IP: ip, Sort: query.Get("sort"), Order: query.Get("order"), User: canonicalUser(query.Get("user")), Type: query.Get("type"), Offset: offset, Limit: limit}
	if !filter.validSort() || len(query["sort"]) > 1 || len(query["order"]) > 1 {
		accountError(w, 400, "排序字段或方向无效")
		return
	}
	if filter.Type != "" && !slices.Contains(auditTypes, filter.Type) {
		accountError(w, 400, "未知事件类型")
		return
	}
	events, total, err := b.config.Accounts.readAudit(filter)
	if err != nil {
		accountError(w, 503, "无法读取审计日志")
		return
	}
	writeJSON(w, 200, map[string]any{"events": events, "total": total, "offset": offset, "limit": limit, "types": auditTypes})
}

var sessionLog = slog.New(slog.NewJSONHandler(os.Stderr, nil))

func sessionKind(r joinRequest) string {
	if r.assist {
		return "assist"
	}
	if r.account {
		return "account"
	}
	return "code"
}

func (b *broker) logger() *slog.Logger {
	if b.diagnostics != nil {
		return b.diagnostics
	}
	return sessionLog
}
