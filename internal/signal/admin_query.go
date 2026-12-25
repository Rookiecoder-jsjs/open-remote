// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"cmp"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	adminCacheTTL       = 10 * time.Second
	adminCacheThreshold = 128
)

type cachedAdminAccount struct {
	email          string
	registrationIP string
	lastLoginIP    string
	createdAt      int64
	lastLogin      int64
	devices        int
	twoFactor      bool
	disabled       bool
	invited        bool
	deleting       bool
	lockedUntil    int64
}

type cachedAdminDevice struct {
	user       string
	id         string
	name       string
	platform   string
	appVersion string
	appBuild   string
	protocol   int
	lastSeen   int64
	assistID   string
}

type adminSnapshot struct {
	built    time.Time
	accounts []cachedAdminAccount
	devices  []cachedAdminDevice
	byKey    map[string]cachedAdminDevice
}

type adminCacheState struct {
	mu       sync.Mutex
	snapshot *adminSnapshot
}

func (b *broker) invalidateAdminCache() {
	b.adminCache.mu.Lock()
	b.adminCache.snapshot = nil
	b.adminCache.mu.Unlock()
}

// countAccounts counts user JSON files with a single ReadDir, avoiding opening
// thousands of files on every 5-second overview refresh.
func (s *AccountStore) countAccounts() (int, error) {
	entries, err := os.ReadDir(filepath.Join(s.directory, "users"))
	if err != nil {
		return 0, err
	}
	n := 0
	for _, entry := range entries {
		name := entry.Name()
		if !entry.IsDir() && strings.HasSuffix(name, ".json") && !strings.HasPrefix(name, ".") {
			n++
		}
	}
	return n, nil
}

// loadAdminSnapshot loads account and device metadata from disk. For larger
// stores it reuses a short-lived snapshot so paging, sorting, and tab switches
// do not re-read thousands of files; live online/busy/version state is always
// overlaid fresh from broker memory.
func (b *broker) loadAdminSnapshot() (*adminSnapshot, error) {
	b.adminCache.mu.Lock()
	defer b.adminCache.mu.Unlock()
	if snap := b.adminCache.snapshot; snap != nil && time.Since(snap.built) < adminCacheTTL {
		return snap, nil
	}
	store := b.config.Accounts
	users, records, err := store.accountUsers()
	if err != nil {
		return nil, err
	}
	accounts := make([]cachedAdminAccount, 0, len(users))
	devices := make([]cachedAdminDevice, 0, len(users)*2)
	byKey := make(map[string]cachedAdminDevice, len(users)*2)
	for _, user := range users {
		record := records[user]
		devs, _ := store.knownDevices(user)
		accounts = append(accounts, cachedAdminAccount{
			email:          user,
			registrationIP: record.RegistrationIP,
			lastLoginIP:    record.LastLoginIP,
			createdAt:      store.recordCreatedAt(user, record),
			lastLogin:      record.LastLogin,
			devices:        len(devs),
			twoFactor:      record.TOTPSecret != "",
			disabled:       record.Disabled,
			invited:        record.Invited,
			deleting:       record.Deleting,
			lockedUntil:    record.LockedUntil,
		})
		for _, dev := range devs {
			sw := cleanDeviceSoftware(dev)
			item := cachedAdminDevice{
				user:       user,
				id:         dev.ID,
				name:       dev.Name,
				platform:   dev.Platform,
				appVersion: sw.version,
				appBuild:   sw.build,
				protocol:   sw.protocol,
				lastSeen:   dev.LastSeen,
				assistID:   dev.AssistID,
			}
			devices = append(devices, item)
			byKey[user+"/"+dev.ID] = item
		}
	}
	snap := &adminSnapshot{built: time.Now(), accounts: accounts, devices: devices, byKey: byKey}
	if len(users) >= adminCacheThreshold {
		b.adminCache.snapshot = snap
	} else {
		b.adminCache.snapshot = nil
	}
	return snap, nil
}

// cachedSnapshot returns a fresh cached snapshot if one already exists, without
// triggering a full disk scan.
func (b *broker) cachedSnapshot() *adminSnapshot {
	b.adminCache.mu.Lock()
	defer b.adminCache.mu.Unlock()
	if snap := b.adminCache.snapshot; snap != nil && time.Since(snap.built) < adminCacheTTL {
		return snap
	}
	return nil
}

type adminPageQuery struct {
	offset int
	limit  int
	paged  bool
	sort   string
	order  string
}

func parseAdminPageQuery(r *http.Request, validSorts []string) (adminPageQuery, bool) {
	if r == nil || r.URL == nil || r.URL.RawQuery == "" {
		return adminPageQuery{}, true
	}
	q := r.URL.Query()
	offset, _ := strconv.Atoi(q.Get("offset"))
	limit, _ := strconv.Atoi(q.Get("limit"))
	if offset < 0 {
		offset = 0
	}
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	sortField := q.Get("sort")
	order := q.Get("order")
	if len(q["sort"]) > 1 || len(q["order"]) > 1 {
		return adminPageQuery{}, false
	}
	if sortField == "" {
		if order != "" {
			return adminPageQuery{}, false
		}
	} else {
		if !slices.Contains(validSorts, sortField) || (order != "asc" && order != "desc") {
			return adminPageQuery{}, false
		}
	}
	return adminPageQuery{offset: offset, limit: limit, paged: true, sort: sortField, order: order}, true
}

func slicePage[T any](items []T, offset, limit int) []T {
	if offset >= len(items) {
		return []T{}
	}
	end := min(len(items), offset+limit)
	return items[offset:end]
}

func looksLikeIPQuery(q string) bool {
	if q == "" {
		return false
	}
	hasSep := false
	for _, r := range q {
		switch {
		case r >= '0' && r <= '9':
		case r >= 'a' && r <= 'f':
		case r == '.' || r == ':':
			hasSep = true
		default:
			return false
		}
	}
	return hasSep
}

func compareOptionalIP(a, b string, desc bool) int {
	aa, aErr := netip.ParseAddr(a)
	ba, bErr := netip.ParseAddr(b)
	aOK, bOK := aErr == nil, bErr == nil
	if aOK != bOK {
		if aOK {
			return -1
		}
		return 1
	}
	if !aOK {
		return 0
	}
	aa, ba = aa.Unmap(), ba.Unmap()
	if aa.Is4() != ba.Is4() {
		if aa.Is4() {
			return -1
		}
		return 1
	}
	n := aa.Compare(ba)
	if desc {
		return -n
	}
	return n
}

func compareOptionalInt64(a, b int64, zeroEmpty, desc bool) int {
	aEmpty, bEmpty := zeroEmpty && a == 0, zeroEmpty && b == 0
	if aEmpty != bEmpty {
		if aEmpty {
			return 1
		}
		return -1
	}
	if aEmpty {
		return 0
	}
	n := cmp.Compare(a, b)
	if desc {
		return -n
	}
	return n
}

func compareOptionalText(a, b string, desc bool) int {
	aEmpty, bEmpty := a == "", b == ""
	if aEmpty != bEmpty {
		if aEmpty {
			return 1
		}
		return -1
	}
	if aEmpty {
		return 0
	}
	n := compareNumericText(strings.ToLower(a), strings.ToLower(b))
	if desc {
		return -n
	}
	return n
}

func compareNumericText(a, b string) int {
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		ad := a[i] >= '0' && a[i] <= '9'
		bd := b[j] >= '0' && b[j] <= '9'
		if ad && bd {
			i0, j0 := i, j
			for i < len(a) && a[i] >= '0' && a[i] <= '9' {
				i++
			}
			for j < len(b) && b[j] >= '0' && b[j] <= '9' {
				j++
			}
			na := strings.TrimLeft(a[i0:i], "0")
			nb := strings.TrimLeft(b[j0:j], "0")
			if len(na) != len(nb) {
				return cmp.Compare(len(na), len(nb))
			}
			if na != nb {
				return strings.Compare(na, nb)
			}
			if (i - i0) != (j - j0) {
				return cmp.Compare(i-i0, j-j0)
			}
			continue
		}
		if a[i] != b[j] {
			return cmp.Compare(a[i], b[j])
		}
		i++
		j++
	}
	return cmp.Compare(len(a), len(b))
}

func compareOptionalVersion(av, ab, bv, bb string, desc bool) int {
	aEmpty, bEmpty := !validAppVersion(av), !validAppVersion(bv)
	if aEmpty != bEmpty {
		if aEmpty {
			return 1
		}
		return -1
	}
	if aEmpty {
		return 0
	}
	n := compareAppVersion(av, bv)
	if n == 0 {
		n = compareNumericText(strings.ToLower(ab), strings.ToLower(bb))
	}
	if desc {
		return -n
	}
	return n
}

func queryValues(r *http.Request) url.Values {
	if r == nil || r.URL == nil {
		return url.Values{}
	}
	return r.URL.Query()
}

func versionMatchesFilter(appVersion, filter string) bool {
	if filter == "" {
		return true
	}
	if filter == "unknown" || filter == "未知" || filter == "旧版" || filter == "—" {
		return appVersion == ""
	}
	clean := strings.TrimPrefix(strings.TrimPrefix(filter, "v"), "V")
	return appVersion == clean || strings.HasPrefix(appVersion, clean+".")
}
