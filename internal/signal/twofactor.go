// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base32"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Two-factor sign-in uses RFC 6238 TOTP: SHA-1, 30-second steps, 6 digits,
// which every authenticator app understands.
const (
	totpPeriod         = 30
	totpDigits         = 6
	totpSkew           = 1 // steps accepted either side of now
	totpSetupTTL       = 10 * time.Minute
	twoFactorTicketTTL = 5 * time.Minute
	recoveryCodeCount  = 10
	maxFailedAttempts  = 5
	lockoutDuration    = 15 * time.Minute
	totpIssuer         = "OpenRemote"
)

var (
	totpCodeRule     = regexp.MustCompile(`^[0-9]{6}$`)
	recoveryCodeRule = regexp.MustCompile(`^[a-z2-7]{10}$`)

	errTwoFactorCode   = errors.New("验证码不正确")
	errTwoFactorTicket = errors.New("两步验证已超时，请重新登录")
	errTwoFactorOff    = errors.New("尚未开启两步验证")
	errTwoFactorOn     = errors.New("已开启两步验证")
	errTwoFactorSetup  = errors.New("请重新开始设置两步验证")
	errAccountDisabled = errors.New("账号已被管理员禁用")
	errBadCredentials  = errors.New("邮箱或密码不正确")
)

// lockedError reports a temporarily locked account and when it unlocks.
type lockedError struct{ until time.Time }

func (e lockedError) Error() string {
	minutes := int(time.Until(e.until).Round(time.Minute) / time.Minute)
	if minutes < 1 {
		minutes = 1
	}
	return fmt.Sprintf("尝试次数过多，账号已锁定，请 %d 分钟后再试", minutes)
}

var base32NoPad = base32.StdEncoding.WithPadding(base32.NoPadding)

func newTOTPSecret() (string, error) {
	raw := make([]byte, 20)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base32NoPad.EncodeToString(raw), nil
}

// totpAt returns the code for one time step.
func totpAt(secret string, step int64) (string, error) {
	key, err := base32NoPad.DecodeString(strings.ToUpper(secret))
	if err != nil {
		return "", err
	}
	var counter [8]byte
	binary.BigEndian.PutUint64(counter[:], uint64(step))
	mac := hmac.New(sha1.New, key)
	mac.Write(counter[:])
	sum := mac.Sum(nil)
	offset := sum[len(sum)-1] & 0x0f
	value := binary.BigEndian.Uint32(sum[offset:offset+4]) & 0x7fffffff
	return fmt.Sprintf("%06d", value%1000000), nil
}

func totpStep(now time.Time) int64 { return now.Unix() / totpPeriod }

// matchTOTP returns the matching step within the skew window, or -1.
func matchTOTP(secret, code string, now time.Time) int64 {
	if !totpCodeRule.MatchString(code) {
		return -1
	}
	current := totpStep(now)
	found := int64(-1)
	for step := current - totpSkew; step <= current+totpSkew; step++ {
		want, err := totpAt(secret, step)
		if err == nil && subtle.ConstantTimeCompare([]byte(want), []byte(code)) == 1 {
			found = step
		}
	}
	return found
}

func totpURI(user, secret string) string {
	label := url.PathEscape(totpIssuer + ":" + user)
	query := url.Values{}
	query.Set("secret", secret)
	query.Set("issuer", totpIssuer)
	query.Set("algorithm", "SHA1")
	query.Set("digits", fmt.Sprint(totpDigits))
	query.Set("period", fmt.Sprint(totpPeriod))
	return "otpauth://totp/" + label + "?" + query.Encode()
}

const recoveryAlphabet = "abcdefghijklmnopqrstuvwxyz234567"

// newRecoveryCodes returns codes shown once ("abcde-fghij") and their hashes.
func newRecoveryCodes() (codes, hashes []string, err error) {
	for range recoveryCodeCount {
		raw := make([]byte, 10)
		if _, err = rand.Read(raw); err != nil {
			return nil, nil, err
		}
		for i, b := range raw {
			raw[i] = recoveryAlphabet[b&31]
		}
		code := string(raw)
		codes = append(codes, code[:5]+"-"+code[5:])
		hashes = append(hashes, recoveryHash(code))
	}
	return codes, hashes, nil
}

func normalizeRecoveryCode(code string) string {
	code = strings.ToLower(strings.TrimSpace(code))
	code = strings.ReplaceAll(strings.ReplaceAll(code, "-", ""), " ", "")
	return code
}

func recoveryHash(normalized string) string {
	sum := sha256.Sum256([]byte("openremote-recovery:" + normalized))
	return hex.EncodeToString(sum[:])
}

// twoFactorTicket is the short-lived proof that the password was right,
// exchanged for a session once the second factor checks out.
type twoFactorTicket struct {
	user    string
	device  *LoginDevice
	version string
	expires time.Time
}

// updateRecord changes a user's record under the store lock.
func (s *AccountStore) updateRecord(user string, change func(*credentialRecord) error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.updateRecordLocked(user, change)
}

func (s *AccountStore) updateRecordLocked(user string, change func(*credentialRecord) error) error {
	file := s.userFile(user)
	var record credentialRecord
	if err := readJSON(file, &record); err != nil {
		return err
	}
	if record.Deleting {
		return errDeletionPending
	}
	if err := change(&record); err != nil {
		return err
	}
	return atomicJSON(file, record)
}

func (s *AccountStore) readRecord(user string) (credentialRecord, error) {
	var record credentialRecord
	err := readJSON(s.userFile(user), &record)
	return record, err
}

// lockState returns a lockedError while the account is locked.
func lockState(record credentialRecord, now time.Time) error {
	if record.LockedUntil > now.Unix() {
		return lockedError{until: time.Unix(record.LockedUntil, 0)}
	}
	return nil
}

// recordFailure counts a wrong password or code and locks the account on the
// fifth in a row. It returns the lock error when this attempt locked it.
func (s *AccountStore) recordFailure(user, kind, ip string) error {
	var locked error
	now := time.Now()
	err := s.updateRecord(user, func(record *credentialRecord) error {
		if record.LockedUntil <= now.Unix() && record.LockedUntil != 0 {
			record.LockedUntil = 0
		}
		record.FailedAttempts++
		if record.FailedAttempts >= maxFailedAttempts {
			record.FailedAttempts = 0
			record.LockedUntil = now.Add(lockoutDuration).Unix()
			locked = lockedError{until: now.Add(lockoutDuration)}
		}
		return nil
	})
	if err != nil {
		return nil
	}
	s.audit(AuditEvent{Type: "login_failed", User: user, IP: ip, Detail: kind})
	if locked != nil {
		s.audit(AuditEvent{Type: "account_locked", User: user, IP: ip, Detail: fmt.Sprintf("连续 %d 次错误", maxFailedAttempts)})
	}
	return locked
}

func (s *AccountStore) clearFailures(user, ip string) {
	now := time.Now().Unix()
	_ = s.updateRecord(user, func(record *credentialRecord) error {
		record.FailedAttempts, record.LockedUntil = 0, 0
		record.LastLoginIP = ip
		record.LastLogin = now
		return nil
	})
}

// checkSecondFactor verifies a TOTP or recovery code against the record and
// consumes it (replayed TOTP steps and used recovery codes are refused).
// Call with s.mu held; the record is written by the caller.
func (s *AccountStore) checkSecondFactorLocked(record *credentialRecord, code string, now time.Time) bool {
	if record.TOTPSecret == "" {
		return false
	}
	code = strings.TrimSpace(code)
	if totpCodeRule.MatchString(code) {
		secret, err := s.decryptSecret(record.TOTPSecret)
		if err != nil {
			return false
		}
		step := matchTOTP(secret, code, now)
		if step < 0 || step <= record.TOTPLastStep {
			return false
		}
		record.TOTPLastStep = step
		return true
	}
	normalized := normalizeRecoveryCode(code)
	if !recoveryCodeRule.MatchString(normalized) {
		return false
	}
	hash := recoveryHash(normalized)
	for i, stored := range record.RecoveryHashes {
		if subtle.ConstantTimeCompare([]byte(stored), []byte(hash)) == 1 {
			record.RecoveryHashes = append(record.RecoveryHashes[:i:i], record.RecoveryHashes[i+1:]...)
			return true
		}
	}
	return false
}

// verifySecondFactor checks and consumes a code; wrong codes count towards
// the lockout. usedRecovery reports whether a recovery code was spent.
func (s *AccountStore) verifySecondFactor(user, code, ip string) (usedRecovery bool, err error) {
	now := time.Now()
	ok := false
	updateErr := s.updateRecord(user, func(record *credentialRecord) error {
		if err := lockState(*record, now); err != nil {
			return err
		}
		if record.TOTPSecret == "" {
			return errTwoFactorOff
		}
		before := len(record.RecoveryHashes)
		ok = s.checkSecondFactorLocked(record, code, now)
		usedRecovery = ok && len(record.RecoveryHashes) < before
		if !ok {
			return errTwoFactorCode
		}
		return nil
	})
	switch {
	case ok:
		return usedRecovery, nil
	case errors.Is(updateErr, errTwoFactorCode):
		if locked := s.recordFailure(user, "two_factor", ip); locked != nil {
			return false, locked
		}
		return false, errTwoFactorCode
	case updateErr != nil:
		return false, updateErr
	}
	return false, errTwoFactorCode
}

func (s *AccountStore) newTicket(user string, device *LoginDevice, version string) (string, time.Time, error) {
	ticket, err := randomHex(32)
	if err != nil {
		return "", time.Time{}, err
	}
	expires := time.Now().Add(twoFactorTicketTTL)
	s.ticketMu.Lock()
	defer s.ticketMu.Unlock()
	now := time.Now()
	for key, entry := range s.tickets {
		if !entry.expires.After(now) {
			delete(s.tickets, key)
		}
	}
	if len(s.tickets) >= 4096 {
		return "", time.Time{}, errors.New("账号服务正忙，请稍后再试")
	}
	s.tickets[tokenKey(ticket)] = &twoFactorTicket{user: user, device: device, version: version, expires: expires}
	return ticket, expires, nil
}

func (s *AccountStore) peekTicket(ticket string) (*twoFactorTicket, bool) {
	if !tokenRule.MatchString(ticket) {
		return nil, false
	}
	s.ticketMu.Lock()
	defer s.ticketMu.Unlock()
	entry := s.tickets[tokenKey(ticket)]
	if entry == nil || !entry.expires.After(time.Now()) {
		delete(s.tickets, tokenKey(ticket))
		return nil, false
	}
	return entry, true
}

func (s *AccountStore) dropTicket(ticket string) {
	s.ticketMu.Lock()
	delete(s.tickets, tokenKey(ticket))
	s.ticketMu.Unlock()
}

// LoginResult is either a session or a pending two-factor challenge.
type LoginResult struct {
	Session        *AccountSession
	Ticket         string
	TicketExpires  time.Time
	BoundNewDevice bool
}

// completeTwoFactor exchanges a ticket and code for a session.
func (s *AccountStore) completeTwoFactor(ticket, code, ip string) (AccountSession, *twoFactorTicket, error) {
	entry, ok := s.peekTicket(ticket)
	if !ok {
		return AccountSession{}, nil, errTwoFactorTicket
	}
	record, err := s.readRecord(entry.user)
	if err != nil || record.Disabled || entry.version != record.SessionVersion {
		s.dropTicket(ticket)
		if err == nil && record.Disabled {
			return AccountSession{}, entry, errAccountDisabled
		}
		return AccountSession{}, entry, errTwoFactorTicket
	}
	usedRecovery, err := s.verifySecondFactor(entry.user, code, ip)
	if err != nil {
		var locked lockedError
		if errors.As(err, &locked) {
			s.dropTicket(ticket)
		}
		return AccountSession{}, entry, err
	}
	s.dropTicket(ticket)
	session, err := s.createSessionFrom(entry.user, entry.device, entry.version, ip, sessionTwoFactor)
	if err != nil {
		return AccountSession{}, entry, err
	}
	s.clearFailures(entry.user, ip)
	detail := "密码 + 验证码"
	if usedRecovery {
		detail = "密码 + 恢复码"
	}
	s.audit(AuditEvent{Type: "login", User: entry.user, IP: ip, Device: deviceIDOf(entry.device), Detail: detail})
	return session, entry, nil
}

func deviceIDOf(device *LoginDevice) string {
	if device == nil {
		return ""
	}
	return device.ID
}

// TwoFactorSetup is what the app shows to add the account to an
// authenticator: the otpauth URI (as a QR code) and the key for manual entry.
type TwoFactorSetup struct {
	Secret  string `json:"secret"`
	URI     string `json:"uri"`
	Expires int64  `json:"expires"`
}

func (s *AccountStore) beginTwoFactor(user string) (TwoFactorSetup, error) {
	secret, err := newTOTPSecret()
	if err != nil {
		return TwoFactorSetup{}, err
	}
	sealed, err := s.encryptSecret(secret)
	if err != nil {
		return TwoFactorSetup{}, err
	}
	expires := time.Now().Add(totpSetupTTL)
	err = s.updateRecord(user, func(record *credentialRecord) error {
		if record.TOTPSecret != "" {
			return errTwoFactorOn
		}
		record.TOTPPending, record.TOTPPendingExpires = sealed, expires.Unix()
		return nil
	})
	if err != nil {
		return TwoFactorSetup{}, err
	}
	return TwoFactorSetup{Secret: secret, URI: totpURI(user, secret), Expires: expires.Unix()}, nil
}

// enableTwoFactor confirms the pending secret with a code from the
// authenticator, stores fresh recovery codes and ends every other session.
// It returns the recovery codes and a new session for the caller.
func (s *AccountStore) enableTwoFactor(id identity, code, ip string) ([]string, AccountSession, error) {
	codes, hashes, err := newRecoveryCodes()
	if err != nil {
		return nil, AccountSession{}, err
	}
	version, err := randomHex(16)
	if err != nil {
		return nil, AccountSession{}, err
	}
	now := time.Now()
	wrong := false
	err = s.updateRecord(id.User, func(record *credentialRecord) error {
		if err := lockState(*record, now); err != nil {
			return err
		}
		if record.TOTPSecret != "" {
			return errTwoFactorOn
		}
		if record.TOTPPending == "" || record.TOTPPendingExpires <= now.Unix() {
			return errTwoFactorSetup
		}
		secret, err := s.decryptSecret(record.TOTPPending)
		if err != nil {
			return errTwoFactorSetup
		}
		step := matchTOTP(secret, strings.TrimSpace(code), now)
		if step < 0 {
			wrong = true
			return errTwoFactorCode
		}
		record.TOTPSecret, record.TOTPPending, record.TOTPPendingExpires = record.TOTPPending, "", 0
		record.TOTPLastStep = step
		record.RecoveryHashes = hashes
		record.SessionVersion = version
		return nil
	})
	if wrong {
		if locked := s.recordFailure(id.User, "two_factor", ip); locked != nil {
			return nil, AccountSession{}, locked
		}
		return nil, AccountSession{}, errTwoFactorCode
	}
	if err != nil {
		return nil, AccountSession{}, err
	}
	s.mu.Lock()
	session, err := s.issueSessionLocked(id.User, id.Device, version)
	s.mu.Unlock()
	if err != nil {
		return nil, AccountSession{}, err
	}
	s.audit(AuditEvent{Type: "2fa_enabled", User: id.User, IP: ip})
	return codes, session, nil
}

// disableTwoFactor needs the password and a current code (or recovery code).
func (s *AccountStore) disableTwoFactor(user, password, code, ip string) error {
	record, err := s.readRecord(user)
	if err != nil {
		return err
	}
	if err := lockState(record, time.Now()); err != nil {
		return err
	}
	if record.TOTPSecret == "" {
		return errTwoFactorOff
	}
	if len(password) > 256 || subtle.ConstantTimeCompare(passwordHash(password, record.Salt), record.Hash) != 1 {
		if locked := s.recordFailure(user, "password", ip); locked != nil {
			return locked
		}
		return errors.New("密码不正确")
	}
	if _, err := s.verifySecondFactor(user, code, ip); err != nil {
		return err
	}
	if err := s.updateRecord(user, func(record *credentialRecord) error {
		record.TOTPSecret, record.TOTPLastStep, record.RecoveryHashes = "", 0, nil
		record.TOTPPending, record.TOTPPendingExpires = "", 0
		record.FailedAttempts = 0
		return nil
	}); err != nil {
		return err
	}
	s.audit(AuditEvent{Type: "2fa_disabled", User: user, IP: ip})
	return nil
}

// regenerateRecoveryCodes replaces all recovery codes after a code check.
func (s *AccountStore) regenerateRecoveryCodes(user, code, ip string) ([]string, error) {
	if _, err := s.verifySecondFactor(user, code, ip); err != nil {
		return nil, err
	}
	codes, hashes, err := newRecoveryCodes()
	if err != nil {
		return nil, err
	}
	if err := s.updateRecord(user, func(record *credentialRecord) error {
		if record.TOTPSecret == "" {
			return errTwoFactorOff
		}
		record.RecoveryHashes = hashes
		return nil
	}); err != nil {
		return nil, err
	}
	s.audit(AuditEvent{Type: "2fa_recovery_regenerated", User: user, IP: ip})
	return codes, nil
}

// resetTwoFactor (admin) removes 2FA and signs the account out everywhere.
func (s *AccountStore) resetTwoFactor(user string) error {
	version, err := randomHex(16)
	if err != nil {
		return err
	}
	return s.updateRecord(user, func(record *credentialRecord) error {
		record.TOTPSecret, record.TOTPLastStep, record.RecoveryHashes = "", 0, nil
		record.TOTPPending, record.TOTPPendingExpires = "", 0
		record.SessionVersion = version
		return nil
	})
}

// revokeSessions ends every session of the account.
func (s *AccountStore) revokeSessions(user string) error {
	version, err := randomHex(16)
	if err != nil {
		return err
	}
	return s.updateRecord(user, func(record *credentialRecord) error {
		record.SessionVersion = version
		return nil
	})
}

func (s *AccountStore) setDisabled(user string, disabled bool) error {
	return s.updateRecord(user, func(record *credentialRecord) error {
		record.Disabled = disabled
		return nil
	})
}

// issueSessionLocked writes a session for an already-bound device (or none).
func (s *AccountStore) issueSessionLocked(user, deviceID, version string) (AccountSession, error) {
	if !s.sessionVersionMatches(user, version) {
		return AccountSession{}, errTwoFactorTicket
	}
	token, err := randomHex(32)
	if err != nil {
		return AccountSession{}, err
	}
	id := identity{Verified2FA: true, User: user, Expires: time.Now().Add(accountLifetime).Unix(), Device: deviceID, Version: version, key: tokenKey(token)}
	if err := atomicJSON(filepath.Join(s.directory, "sessions", id.key+".json"), id); err != nil {
		return AccountSession{}, errors.New("无法创建登录会话")
	}
	return AccountSession{User: user, Token: token, Expires: id.Expires}, nil
}

// TwoFactorStatus is shown on the account security page.
type TwoFactorStatus struct {
	Enabled           bool `json:"enabled"`
	RecoveryRemaining int  `json:"recoveryRemaining"`
}

func (s *AccountStore) twoFactorStatus(user string) TwoFactorStatus {
	record, err := s.readRecord(user)
	if err != nil {
		return TwoFactorStatus{}
	}
	return TwoFactorStatus{Enabled: record.TOTPSecret != "", RecoveryRemaining: len(record.RecoveryHashes)}
}

// recordCreatedAt falls back to the file's modification time for records
// written before CreatedAt existed.
func (s *AccountStore) recordCreatedAt(user string, record credentialRecord) int64 {
	if record.CreatedAt != 0 {
		return record.CreatedAt
	}
	if info, err := os.Stat(s.userFile(user)); err == nil {
		return info.ModTime().Unix()
	}
	return 0
}
