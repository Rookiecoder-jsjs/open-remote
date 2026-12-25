// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"time"
)

const qrLifetime = 2 * time.Minute

var qrCodeRule = regexp.MustCompile(`^[0-9a-f]{48}$`)

type qrDevice struct {
	Name     string `json:"name"`
	Platform string `json:"platform"`
	// ID binds the desktop to the account when the code is claimed. It is
	// not shown to the approving phone.
	ID string `json:"id,omitempty"`
}

type qrInfo struct {
	Device   qrDevice `json:"device"`
	Check    string   `json:"check"`
	Expires  int64    `json:"expires"`
	Approved bool     `json:"approved"`
}

type qrCredentials struct {
	Code string `json:"code"`
	Poll string `json:"poll,omitempty"`
}

type qrRequest struct {
	info     qrInfo
	poll     [sha256.Size]byte
	owner    identity
	deviceID string
}

func (b *broker) qrAvailable(w http.ResponseWriter) bool {
	if b.config.Accounts != nil {
		return true
	}
	accountError(w, http.StatusNotFound, "服务器未启用账号功能")
	return false
}

func (b *broker) startQR(w http.ResponseWriter, r *http.Request) {
	if !b.qrAvailable(w) {
		return
	}
	if !b.admit("qr", b.requestIP(r)) {
		accountError(w, http.StatusTooManyRequests, "请求过多，请稍后再试")
		return
	}
	var device qrDevice
	if !decodeAccountJSON(w, r, &device) {
		return
	}
	device.Name = strings.TrimSpace(device.Name)
	if !validDeviceName(device.Name) || !slices.Contains(loginPlatforms, device.Platform) ||
		device.ID != "" && !deviceRule.MatchString(device.ID) {
		accountError(w, http.StatusBadRequest, "设备信息无效")
		return
	}
	deviceID := device.ID
	device.ID = ""
	code, codeErr := randomHex(24)
	poll, pollErr := randomHex(32)
	if codeErr != nil || pollErr != nil {
		accountError(w, http.StatusServiceUnavailable, "无法创建扫码登录")
		return
	}
	now := time.Now()
	info := qrInfo{Device: device, Check: strings.ToUpper(code[:6]), Expires: now.Add(qrLifetime).Unix()}
	b.qrMu.Lock()
	for id, entry := range b.qrRequests {
		if entry.info.Expires <= now.Unix() {
			delete(b.qrRequests, id)
		}
	}
	if len(b.qrRequests) >= 256 || b.qrRequests[code] != nil {
		b.qrMu.Unlock()
		accountError(w, http.StatusServiceUnavailable, "扫码服务暂时繁忙")
		return
	}
	b.qrRequests[code] = &qrRequest{info: info, poll: sha256.Sum256([]byte(poll)), deviceID: deviceID}
	b.qrMu.Unlock()
	writeJSON(w, http.StatusCreated, struct {
		qrCredentials
		Check   string `json:"check"`
		Expires int64  `json:"expires"`
	}{qrCredentials: qrCredentials{Code: code, Poll: poll}, Check: info.Check, Expires: info.Expires})
}

func (b *broker) infoQR(w http.ResponseWriter, r *http.Request) {
	if !b.qrAvailable(w) {
		return
	}
	var credential qrCredentials
	if !decodeAccountJSON(w, r, &credential) {
		return
	}
	b.qrMu.Lock()
	entry := b.currentQR(credential.Code)
	var info qrInfo
	if entry != nil {
		info = entry.info
	}
	b.qrMu.Unlock()
	if entry == nil {
		expiredQR(w)
		return
	}
	writeJSON(w, http.StatusOK, info)
}

func (b *broker) approveQR(w http.ResponseWriter, r *http.Request) {
	if !b.qrAvailable(w) {
		return
	}
	id, valid := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !valid {
		accountError(w, http.StatusUnauthorized, "请登录后确认")
		return
	}
	var credential qrCredentials
	if !decodeAccountJSON(w, r, &credential) {
		return
	}
	b.qrMu.Lock()
	entry := b.currentQR(credential.Code)
	if entry == nil {
		b.qrMu.Unlock()
		expiredQR(w)
		return
	}
	if entry.info.Approved {
		b.qrMu.Unlock()
		accountError(w, http.StatusConflict, "此次扫码已经确认")
		return
	}
	if !b.config.Accounts.alive(id) {
		b.qrMu.Unlock()
		accountError(w, http.StatusUnauthorized, "登录已失效")
		return
	}
	entry.owner = id
	entry.info.Approved = true
	b.qrMu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) claimQR(w http.ResponseWriter, r *http.Request) {
	if !b.qrAvailable(w) {
		return
	}
	var credential qrCredentials
	if !decodeAccountJSON(w, r, &credential) {
		return
	}
	b.qrMu.Lock()
	entry := b.currentQR(credential.Code)
	if entry == nil || !matchesPoll(entry, credential.Poll) {
		b.qrMu.Unlock()
		expiredQR(w)
		return
	}
	if !entry.info.Approved {
		b.qrMu.Unlock()
		w.WriteHeader(http.StatusAccepted)
		return
	}
	owner := entry.owner
	var device *LoginDevice
	if entry.deviceID != "" {
		device = &LoginDevice{ID: entry.deviceID, Name: entry.info.Device.Name, Platform: entry.info.Device.Platform}
	}
	delete(b.qrRequests, credential.Code)
	b.qrMu.Unlock()

	if !b.config.Accounts.sessionVersionMatches(owner.User, owner.Version) {
		expiredQR(w)
		return
	}
	session, err := b.config.Accounts.createSessionFrom(owner.User, device, owner.Version, b.clientIP(r), sessionBasic)
	if errors.Is(err, errDevicesFull) {
		accountError(w, http.StatusConflict, err.Error())
		return
	}
	if err != nil {
		accountError(w, http.StatusServiceUnavailable, "无法创建登录，请刷新二维码")
		return
	}
	b.config.Accounts.clearFailures(owner.User, b.clientIP(r))
	b.config.Accounts.audit(AuditEvent{Type: "login", User: owner.User, IP: b.clientIP(r), Device: deviceIDOf(device), Detail: "扫码"})
	if device != nil {
		b.devicesChanged(owner.User)
	}
	writeJSON(w, http.StatusOK, session)
}

func (b *broker) cancelQR(w http.ResponseWriter, r *http.Request) {
	if !b.qrAvailable(w) {
		return
	}
	var credential qrCredentials
	if !decodeAccountJSON(w, r, &credential) {
		return
	}
	b.qrMu.Lock()
	if entry := b.currentQR(credential.Code); entry != nil && matchesPoll(entry, credential.Poll) {
		delete(b.qrRequests, credential.Code)
	}
	b.qrMu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

// The caller holds qrMu.
func (b *broker) currentQR(code string) *qrRequest {
	if !qrCodeRule.MatchString(code) {
		return nil
	}
	entry := b.qrRequests[code]
	if entry != nil && entry.info.Expires <= time.Now().Unix() {
		delete(b.qrRequests, code)
		return nil
	}
	return entry
}

func matchesPoll(entry *qrRequest, poll string) bool {
	if !tokenRule.MatchString(poll) {
		return false
	}
	digest := sha256.Sum256([]byte(poll))
	return subtle.ConstantTimeCompare(entry.poll[:], digest[:]) == 1
}

func expiredQR(w http.ResponseWriter) {
	accountError(w, http.StatusGone, "二维码已失效，请在桌面刷新二维码")
}
