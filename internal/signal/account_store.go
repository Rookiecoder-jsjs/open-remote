// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/crypto/argon2"
)

const accountLifetime = 30 * 24 * time.Hour

var emailRule = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9._%+-]{0,62}[a-z0-9])?@[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$`)
var deviceRule = regexp.MustCompile(`^[a-f0-9]{32}$`)
var tokenRule = regexp.MustCompile(`^[a-f0-9]{64}$`)

var errAccountExists = errors.New("该邮箱已注册")
var errAccountsFull = errors.New("服务器账号数量已达上限")
var errRegistrationClosed = errors.New("服务器仅限邀请注册，请使用有效的邀请验证码或联系管理员重发")
var errDeletionPending = errors.New("账号正在删除，请重试删除")

// loginPlatforms may sign in; hosts (remote-controllable) are a subset.
var loginPlatforms = []string{"macos", "windows", "android", "linux", "ios", "web"}

func validLoginDevice(d *LoginDevice) bool {
	if d == nil {
		return true
	}
	d.Name = strings.TrimSpace(d.Name)
	return deviceRule.MatchString(d.ID) && validDeviceName(d.Name) && slices.Contains(loginPlatforms, d.Platform)
}

type identity struct {
	Verified2FA   bool   `json:"verified2fa,omitempty"`
	PasswordLogin bool   `json:"passwordLogin,omitempty"`
	User          string `json:"user"`
	Expires       int64  `json:"expires"`
	// Device is the bound device the session signed in on ("" for sessions
	// from older clients). Deleting that device revokes the session.
	Device           string `json:"device,omitempty"`
	Version          string `json:"version,omitempty"`
	key              string
	twoFactorEnabled bool // From the current account record, never the session file.
}

type sessionAuth uint8

const (
	sessionBasic sessionAuth = iota // Registration or QR; no administrator sign-in.
	sessionPassword
	sessionTwoFactor
)

// MaxAccountDevices is how many devices one account can bind.
const MaxAccountDevices = 64

var errDeviceNotFound = errors.New("device not found")

type credentialRecord struct {
	RegistrationIP string `json:"registrationIp,omitempty"`
	LastLoginIP    string `json:"lastLoginIp,omitempty"`
	Email          string `json:"email,omitempty"`
	Salt           []byte
	Hash           []byte
	SessionVersion string `json:"sessionVersion,omitempty"`

	Disabled  bool  `json:"disabled,omitempty"`
	Invited   bool  `json:"invited,omitempty"`
	Deleting  bool  `json:"deleting,omitempty"`
	CreatedAt int64 `json:"createdAt,omitempty"`
	LastLogin int64 `json:"lastLogin,omitempty"`

	// Two-factor sign-in. Secrets are sealed with secret.key; recovery codes
	// are stored only as hashes.
	TOTPSecret         string   `json:"totpSecret,omitempty"`
	TOTPPending        string   `json:"totpPending,omitempty"`
	TOTPPendingExpires int64    `json:"totpPendingExpires,omitempty"`
	TOTPLastStep       int64    `json:"totpLastStep,omitempty"`
	RecoveryHashes     []string `json:"recoveryHashes,omitempty"`

	FailedAttempts int   `json:"failedAttempts,omitempty"`
	LockedUntil    int64 `json:"lockedUntil,omitempty"`
}

// DefaultMaxAccounts is how many accounts the server registers unless
// AccountStore.SetMaxAccounts says otherwise.
const DefaultMaxAccounts = 1024

type AccountStore struct {
	directory   string
	secretKey   []byte
	mu          sync.Mutex
	deleteMu    sync.RWMutex // exclude deletion while consuming email codes and committing credentials
	auditMu     sync.Mutex
	auditReadMu sync.Mutex
	auditDays   int
	maxAccounts int
	notifyMu    sync.Mutex
	ticketMu    sync.Mutex
	tickets     map[string]*twoFactorTicket

	registrationEnabled bool        // protected by mu, including the final registration write
	relayPolicy         RelayPolicy // protected by mu
	wallpaperMu         sync.RWMutex
	wallpaperUploads    bool
}

// SetMaxAccounts changes how many accounts may register. Call it before
// serving; existing accounts stay when the limit drops below their number.
func (s *AccountStore) SetMaxAccounts(limit int) { s.maxAccounts = limit }

func OpenAccounts(directory string) (*AccountStore, error) {
	if directory == "" {
		return nil, errors.New("empty account directory")
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, err
	}
	for _, folder := range []string{"users", "sessions", "devices", "wallpapers", "assist", "assist_configs", "favorites", "quicklaunch", "quicklaunch_icons"} {
		if err := os.MkdirAll(filepath.Join(directory, folder), 0700); err != nil {
			return nil, err
		}
	}
	sweepPendingWrites(directory)
	key, err := loadOrCreateSecretKey(filepath.Join(directory, "secret.key"))
	if err != nil {
		return nil, err
	}
	store := &AccountStore{directory: directory, secretKey: key, maxAccounts: DefaultMaxAccounts, tickets: make(map[string]*twoFactorTicket)}
	// Upgrades keep self-registration open. An unreadable or damaged policy
	// must not silently reopen a server that was made private.
	data, err := os.ReadFile(store.registrationPolicyPath())
	store.registrationEnabled = errors.Is(err, os.ErrNotExist) || (err == nil && strings.TrimSpace(string(data)) == "true")
	// A missing, unreadable or malformed preference never grants permission.
	if data, err := os.ReadFile(store.wallpaperPolicyPath()); err == nil {
		store.wallpaperUploads = strings.TrimSpace(string(data)) == "true"
	}
	store.relayPolicy = loadRelayPolicy(directory)
	return store, nil
}

func (s *AccountStore) registrationPolicyPath() string {
	return filepath.Join(s.directory, "registration.json")
}

func (s *AccountStore) registrationAllowed() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.registrationEnabled
}

func (s *AccountStore) setRegistrationEnabled(enabled bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := atomicJSON(s.registrationPolicyPath(), enabled); err != nil {
		return err
	}
	s.registrationEnabled = enabled
	return nil
}

func canonicalUser(user string) string { return strings.ToLower(strings.TrimSpace(user)) }

func validEmail(email string) bool {
	if len(email) == 0 || len(email) > 254 || !emailRule.MatchString(email) {
		return false
	}
	local, _, ok := strings.Cut(email, "@")
	return ok && !strings.Contains(local, "..")
}

func userStorageKey(user string) string {
	sum := sha256.Sum256([]byte(user))
	return hex.EncodeToString(sum[:])
}

func (s *AccountStore) userFile(user string) string {
	return filepath.Join(s.directory, "users", userStorageKey(user)+".json")
}

func (s *AccountStore) deviceFolder(user string) string {
	return filepath.Join(s.directory, "devices", userStorageKey(user))
}

func (s *AccountStore) exists(user string) (bool, error) {
	user = canonicalUser(user)
	if !validEmail(user) {
		return false, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := os.Stat(s.userFile(user))
	if err == nil {
		return true, nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return false, err
}

// Password length for new accounts, in characters. Sign-in still accepts
// up to 256 bytes so passwords set under the old rule keep working.
const (
	MinPasswordLength = 6
	MaxPasswordLength = 18
)

// Register creates a new account in the store (used by registration endpoints
// and internal integration tests).
func (s *AccountStore) Register(input Credentials) error {
	return s.register(input)
}

func (s *AccountStore) register(input Credentials) error {
	_, err := s.registerFrom(input, "", false)
	return err
}

func validateNewAccount(user, password string) error {
	if !validEmail(user) {
		return errors.New("请输入有效的邮箱地址")
	}
	if n := utf8.RuneCountInString(password); n < MinPasswordLength || n > MaxPasswordLength {
		return fmt.Errorf("密码需为 %d–%d 位", MinPasswordLength, MaxPasswordLength)
	}
	return nil
}

// Invitations reserve a slot, but do not contain a password or permit login.
func (s *AccountStore) reserveInvitation(user string) (string, error) {
	version, err := randomHex(16)
	if err != nil {
		return "", err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return version, s.insertAccountLocked(credentialRecord{Email: user, Invited: true, CreatedAt: time.Now().Unix(), SessionVersion: version})
}

func (s *AccountStore) discardInvitation(user, version string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	record, err := s.readRecord(user)
	if err != nil || !record.Invited || record.Deleting || record.SessionVersion != version {
		return err
	}
	return os.Remove(s.userFile(user))
}

func (s *AccountStore) insertAccountLocked(record credentialRecord) error {
	file := s.userFile(record.Email)
	if _, err := os.Stat(file); err == nil {
		return errAccountExists
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	entries, err := os.ReadDir(filepath.Dir(file))
	if err != nil {
		return err
	}
	if countRecords(entries) >= s.maxAccounts {
		return errAccountsFull
	}
	return atomicJSON(file, record)
}

// Only an invitation code may activate an administrator's reservation.
// Check again at commit time: a registration policy can change during hashing.
func (s *AccountStore) registerFrom(input Credentials, ip string, invited bool) (string, error) {
	user := canonicalUser(input.User)
	if err := validateNewAccount(user, input.Password); err != nil {
		return "", err
	}
	record, err := newCredential(user, input.Password)
	if err != nil {
		return "", err
	}
	record.SessionVersion = hex.EncodeToString(record.Salt)
	record.CreatedAt = time.Now().Unix()
	record.RegistrationIP, record.LastLoginIP = ip, ip
	record.LastLogin = record.CreatedAt
	s.mu.Lock()
	defer s.mu.Unlock()
	if invited {
		err = s.updateRecordLocked(user, func(current *credentialRecord) error {
			if !current.Invited || current.Disabled {
				return errAccountExists
			}
			*current = record
			return nil
		})
	} else if !s.registrationEnabled {
		err = errRegistrationClosed
	} else {
		err = s.insertAccountLocked(record)
	}
	return record.SessionVersion, err
}

func newCredential(user, password string) (credentialRecord, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return credentialRecord{}, err
	}
	return credentialRecord{Email: user, Salt: salt, Hash: passwordHash(password, salt)}, nil
}

func (s *AccountStore) resetPassword(user, password string) error {
	fresh, err := newCredential(user, password)
	if err != nil {
		return err
	}
	// Store the password and the session version together in one atomic write,
	// keeping everything else (two-factor, lockout, disabled) as it was.
	// Older records and sessions both use the empty version until the first reset.
	return s.updateRecord(user, func(record *credentialRecord) error {
		if record.Invited {
			return errBadCredentials
		}
		record.Email, record.Salt, record.Hash = user, fresh.Salt, fresh.Hash
		record.SessionVersion = hex.EncodeToString(fresh.Salt)
		return nil
	})
}

func passwordHash(password string, salt []byte) []byte {
	return argon2.IDKey([]byte(password), salt, 3, 64*1024, 1, 32)
}

// login checks the password. With two-factor sign-in on, it returns a
// ticket instead of a session (completeTwoFactor finishes the sign-in).
func (s *AccountStore) login(input Credentials, ip string) (LoginResult, error) {
	user := canonicalUser(input.User)
	if !validEmail(user) || len(input.Password) > 256 {
		return LoginResult{}, errBadCredentials
	}
	// The dummy record keeps the password check comparable when an account does not exist.
	record, err := s.readRecord(user)
	if err != nil || record.Invited {
		record = credentialRecord{Salt: make([]byte, 16), Hash: make([]byte, 32)}
		err = errBadCredentials
	}
	if len(record.Salt) != 16 || len(record.Hash) != 32 {
		return LoginResult{}, errors.New("账号数据不可用")
	}
	if err == nil {
		if locked := lockState(record, time.Now()); locked != nil {
			s.audit(AuditEvent{Type: "login_failed", User: user, IP: ip, Detail: "locked"})
			return LoginResult{}, locked
		}
	}
	computed := passwordHash(input.Password, record.Salt)
	if subtle.ConstantTimeCompare(computed, record.Hash) != 1 || err != nil {
		if err == nil {
			if locked := s.recordFailure(user, "password", ip); locked != nil {
				return LoginResult{}, locked
			}
		}
		return LoginResult{}, errBadCredentials
	}
	if record.Disabled {
		s.audit(AuditEvent{Type: "login_failed", User: user, IP: ip, Detail: "disabled"})
		return LoginResult{}, errAccountDisabled
	}
	if record.TOTPSecret != "" {
		device := input.Device
		if device != nil {
			copied := *device
			device = &copied
		}
		ticket, expires, err := s.newTicket(user, device, record.SessionVersion)
		if err != nil {
			return LoginResult{}, err
		}
		return LoginResult{Ticket: ticket, TicketExpires: expires}, nil
	}
	session, err := s.createSessionFrom(user, input.Device, record.SessionVersion, ip, sessionPassword)
	if err != nil {
		return LoginResult{}, err
	}
	s.clearFailures(user, ip)
	s.audit(AuditEvent{Type: "login", User: user, IP: ip, Device: deviceIDOf(input.Device), Detail: "密码"})
	return LoginResult{Session: &session}, nil
}

func (s *AccountStore) createSession(user string, device *LoginDevice, version string) (AccountSession, error) {
	return s.createSessionFrom(user, device, version, "", sessionBasic)
}

func (s *AccountStore) createSessionFrom(user string, device *LoginDevice, version, ip string, auth sessionAuth) (AccountSession, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.sessionVersionMatches(user, version) {
		return AccountSession{}, errors.New("登录已失效，请重新登录")
	}
	// A browser is not a device of the account: it cannot be controlled, so
	// it gets a plain session and stays out of the device list.
	if device != nil && device.Platform == "web" {
		device = nil
	}
	if device != nil {
		added, err := s.bindDeviceLocked(user, *device)
		if err != nil {
			return AccountSession{}, err
		}
		if added {
			s.audit(AuditEvent{Type: "device_bind", IP: ip, User: user, Device: device.ID, Detail: device.Name + " · " + device.Platform})
		}
	}
	token, err := randomHex(32)
	if err != nil {
		return AccountSession{}, err
	}
	id := identity{Verified2FA: auth == sessionTwoFactor, PasswordLogin: auth == sessionPassword,
		User: user, Expires: time.Now().Add(accountLifetime).Unix(), Version: version, key: tokenKey(token)}
	if device != nil {
		id.Device = device.ID
		if ip != "" {
			_ = atomicJSON(s.sourcePath(user, device.ID), deviceSource{ip, time.Now().Unix()})
		}
	}
	if err = atomicJSON(filepath.Join(s.directory, "sessions", id.key+".json"), id); err != nil {
		return AccountSession{}, errors.New("无法创建登录会话")
	}
	return AccountSession{User: user, Token: token, Expires: id.Expires}, nil
}

func randomHex(size int) (string, error) {
	value := make([]byte, size)
	if _, err := rand.Read(value); err != nil {
		return "", err
	}
	return hex.EncodeToString(value), nil
}
func tokenKey(token string) string {
	key := sha256.Sum256([]byte(token))
	return hex.EncodeToString(key[:])
}

func (s *AccountStore) authenticate(header string) (identity, bool) {
	if s == nil {
		return identity{}, false
	}
	prefix, secret, ok := strings.Cut(header, " ")
	if !ok || !strings.EqualFold(prefix, "Bearer") || !tokenRule.MatchString(secret) {
		return identity{}, false
	}
	key := tokenKey(secret)
	var id identity
	if readJSON(filepath.Join(s.directory, "sessions", key+".json"), &id) != nil || id.Expires <= time.Now().Unix() || !validEmail(id.User) {
		return identity{}, false
	}
	record, valid := s.sessionRecord(id.User, id.Version)
	if !valid {
		return identity{}, false
	}
	id.twoFactorEnabled = record.TOTPSecret != ""
	if id.Device != "" {
		if _, err := os.Stat(filepath.Join(s.deviceFolder(id.User), id.Device+".json")); err != nil {
			return identity{}, false
		}
	}
	id.key = key
	return id, true
}

func (s *AccountStore) alive(id identity) bool {
	if id.Expires <= time.Now().Unix() {
		return false
	}
	_, err := os.Stat(filepath.Join(s.directory, "sessions", id.key+".json"))
	return err == nil && s.sessionVersionMatches(id.User, id.Version)
}

// sessionVersionMatches is false for sessions from before the last
// sign-out-everywhere, and for disabled or unactivated invited accounts.
func (s *AccountStore) sessionVersionMatches(user, version string) bool {
	_, valid := s.sessionRecord(user, version)
	return valid
}

func (s *AccountStore) sessionRecord(user, version string) (credentialRecord, bool) {
	record, err := s.readRecord(user)
	return record, err == nil && record.SessionVersion == version && !record.Disabled && !record.Invited
}

func (s *AccountStore) saveDevice(user string, device Device, reportsMetadata bool) (Device, error) {
	folder := s.deviceFolder(user)
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := os.MkdirAll(folder, 0700); err != nil {
		return Device{}, err
	}
	path := filepath.Join(folder, device.ID+".json")
	var stored Device
	if err := readJSON(path, &stored); err == nil {
		if stored.Renamed {
			device.Name, device.Renamed = stored.Name, true
		}
		if stored.AssistID != "" {
			device.AssistID = stored.AssistID
		}
		if !reportsMetadata && stored.Platform == device.Platform {
			device.Details = stored.Details
			device.WakeInterfaces = stored.WakeInterfaces
			device.AppVersion, device.AppBuild, device.Protocol = stored.AppVersion, stored.AppBuild, stored.Protocol
		}
	} else if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		entries, err := os.ReadDir(folder)
		if err != nil {
			return Device{}, err
		}
		if countRecords(entries) >= MaxAccountDevices {
			return Device{}, errDevicesFull
		}
	}
	if device.AssistID == "" {
		assistID, err := s.allocateAssistIDLocked(user, device.ID)
		if err != nil {
			return Device{}, err
		}
		device.AssistID = assistID
	}
	device.Online = false
	device.FilesOnline = false
	device.Busy = false
	device.Tools, device.CanWake = false, false
	device.CanUpdate, device.AutoUpdate, device.UpdateFailed = false, false, false
	device.Wallpaper = ""
	device.QuickLaunch = ""
	if err := atomicJSON(path, device); err != nil {
		return Device{}, err
	}
	return device, nil
}

func (s *AccountStore) knownDevices(user string) ([]Device, error) {
	folder := s.deviceFolder(user)
	entries, err := os.ReadDir(folder)
	devices := []Device{}
	if errors.Is(err, os.ErrNotExist) {
		return devices, nil
	}
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		var device Device
		if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".json") && readJSON(filepath.Join(folder, entry.Name()), &device) == nil &&
			device.Platform != "web" { // bound by builds before browsers stopped binding
			devices = append(devices, device)
		}
	}
	return devices, nil
}

func (s *AccountStore) boundDevice(user, id string) (Device, error) {
	var device Device
	err := readJSON(filepath.Join(s.deviceFolder(user), id+".json"), &device)
	return device, err
}

// bindDeviceLocked adds the signing-in device to the account, or refreshes its
// name (unless renamed from the account) and platform when already bound.
func (s *AccountStore) bindDeviceLocked(user string, login LoginDevice) (added bool, err error) {
	folder := s.deviceFolder(user)
	if err := os.MkdirAll(folder, 0700); err != nil {
		return false, err
	}
	path := filepath.Join(folder, login.ID+".json")
	var device Device
	if err := readJSON(path, &device); err == nil {
		if !device.Renamed {
			device.Name = login.Name
		}
		if device.Platform != login.Platform {
			device.Platform = login.Platform
			device.Details = nil
			device.WakeInterfaces = nil
		}
	} else {
		entries, err := os.ReadDir(folder)
		if err != nil {
			return false, err
		}
		if countRecords(entries) >= MaxAccountDevices {
			return false, errDevicesFull
		}
		device = Device{ID: login.ID, Name: login.Name, Platform: login.Platform}
		added = true
	}
	if device.AssistID == "" {
		assistID, err := s.allocateAssistIDLocked(user, device.ID)
		if err != nil {
			return false, err
		}
		device.AssistID = assistID
	}
	device.Online, device.Busy, device.Wallpaper, device.QuickLaunch = false, false, "", ""
	device.LastSeen = time.Now().Unix()
	return added, atomicJSON(path, device)
}

var errDevicesFull = errors.New("此账号设备数量已达上限，请先删除不用的设备")

// touchBoundDevice records a disconnect without overwriting a newer report
// or adding back a device that the account just deleted.
func (s *AccountStore) touchBoundDevice(user, id string, lastSeen int64) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	path := filepath.Join(s.deviceFolder(user), id+".json")
	var device Device
	if err := readJSON(path, &device); err != nil {
		return err
	}
	device.LastSeen = max(device.LastSeen, lastSeen)
	return atomicJSON(path, device)
}

func (s *AccountStore) renameDevice(user, id, name string) error {
	path := filepath.Join(s.deviceFolder(user), id+".json")
	s.mu.Lock()
	defer s.mu.Unlock()
	var device Device
	if err := readJSON(path, &device); err != nil {
		return errDeviceNotFound
	}
	device.Name, device.Renamed = name, true
	return atomicJSON(path, device)
}

func (s *AccountStore) removeDevice(user, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	path := filepath.Join(s.deviceFolder(user), id+".json")
	var stored Device
	_ = readJSON(path, &stored)
	err := os.Remove(path)
	if errors.Is(err, os.ErrNotExist) {
		return errDeviceNotFound
	}
	if err != nil {
		return err
	}
	if stored.AssistID != "" {
		_ = os.Remove(s.assistIndexPath(stored.AssistID))
	}
	_ = os.Remove(s.sourcePath(user, id))
	_ = os.Remove(s.assistConfigPath(user, id))
	_ = os.Remove(s.quickLaunchPath(user, id))
	_ = os.RemoveAll(s.quickLaunchIconsDir(user, id))
	if err := os.Remove(s.wallpaperPath(user, id)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	// Sessions signed in on the device end with it.
	return s.removeOwnedRecords("sessions", user, id)
}

// Session and assistance index files are shared between accounts. Inspect
// their owner rather than deleting a shared folder or trusting a device ID.
func (s *AccountStore) removeOwnedRecords(directory, user, device string) error {
	folder := filepath.Join(s.directory, directory)
	entries, err := os.ReadDir(folder)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		var owner struct{ User, Device string }
		path := filepath.Join(folder, entry.Name())
		if readJSON(path, &owner) == nil && owner.User == user && (device == "" || owner.Device == device) {
			if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
	}
	return nil
}

// Keep the disabled record until the last step: a disk error or restart
// must not let a replacement account inherit a partly removed device tree.
func (s *AccountStore) purgeAccount(user string) error {
	for _, dir := range []string{"sessions", "assist"} {
		if err := s.removeOwnedRecords(dir, user, ""); err != nil {
			return err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	key := userStorageKey(user)
	for _, dir := range []string{"devices", "assist_configs", "wallpapers", "quicklaunch", "quicklaunch_icons"} {
		if err := os.RemoveAll(filepath.Join(s.directory, dir, key)); err != nil {
			return err
		}
	}
	if err := os.Remove(s.favoritesPath(user)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := s.removeRelayPolicyUserLocked(user); err != nil {
		return err
	}
	return os.Remove(s.userFile(user))
}

func validDevice(device Device) bool {
	return deviceRule.MatchString(device.ID) && validDeviceName(device.Name) &&
		slices.Contains([]string{"macos", "windows", "android", "linux"}, device.Platform)
}

func validDeviceName(name string) bool {
	return strings.TrimSpace(name) != "" && utf8.RuneCountInString(name) <= 48 && strings.IndexFunc(name, unicode.IsControl) < 0
}

// pendingPrefix names the temporary files atomicWrite renames into place.
// A process killed mid-write leaves one behind; they are not records.
const pendingPrefix = ".pending-"

// countRecords counts stored records, ignoring hidden and temporary files.
func countRecords(entries []os.DirEntry) int {
	n := 0
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), ".") {
			n++
		}
	}
	return n
}

// sweepPendingWrites removes temporary files left by interrupted writes.
// It runs before the store serves requests, so no write is in flight.
func sweepPendingWrites(directory string) {
	_ = filepath.WalkDir(directory, func(path string, entry os.DirEntry, err error) error {
		if err == nil && !entry.IsDir() && strings.HasPrefix(entry.Name(), pendingPrefix) {
			_ = os.Remove(path)
		}
		return nil
	})
}

func atomicJSON(path string, value any) error {
	return atomicWrite(path, func(w io.Writer) error { return json.NewEncoder(w).Encode(value) })
}

func atomicWrite(path string, write func(io.Writer) error) error {
	file, err := os.CreateTemp(filepath.Dir(path), pendingPrefix)
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	err = write(file)
	if err == nil {
		err = file.Sync()
	}
	if close := file.Close(); err == nil {
		err = close
	}
	if err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
func readJSON(path string, value any) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	return json.NewDecoder(io.LimitReader(file, 64<<10)).Decode(value)
}
