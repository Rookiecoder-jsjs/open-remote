// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/pepedd864/open-remote/internal/appupdate"
)

const (
	defaultServerUpdateInterval      = 6 * time.Hour
	defaultServerUpdateRetryInterval = 15 * time.Minute
	defaultServerReleasePageTemplate = "https://github.com/pepedd864/open-remote-releases/releases/tag/{tag}"
	maxServerUpdateNotesBytes        = 32 * 1024
)

// ServerUpdateConfig controls how /admin checks for newer OpenRemote server
// releases. It only fetches the public signed feed and never sends instance
// identifiers or usage counts.
type ServerUpdateConfig struct {
	Enabled       bool
	FeedURLs      []string
	FeedKey       string
	HTTPClient    *http.Client
	CheckInterval time.Duration
	RetryInterval time.Duration
	Grace         time.Duration
}

// ServerUpdateStatus is reported to administrators in /admin.
type ServerUpdateStatus struct {
	Enabled         bool   `json:"enabled"`
	Status          string `json:"status"`
	CurrentVersion  string `json:"currentVersion,omitempty"`
	LatestVersion   string `json:"latestVersion,omitempty"`
	LatestTag       string `json:"latestTag,omitempty"`
	ReleaseURL      string `json:"releaseUrl,omitempty"`
	Notes           string `json:"notes,omitempty"`
	UpdateAvailable bool   `json:"updateAvailable"`
	CheckedAt       int64  `json:"checkedAt,omitempty"`
}

type serverUpdateChecker struct {
	cfg            ServerUpdateConfig
	currentVersion string
	now            func() time.Time

	mu          sync.Mutex
	checked     bool
	checking    bool
	waiters     []chan ServerUpdateStatus
	lastSerial  int
	lastChecked time.Time
	lastSuccess bool
	status      ServerUpdateStatus
}

func newServerUpdateChecker(cfg ServerUpdateConfig, currentVersion string) *serverUpdateChecker {
	if cfg.CheckInterval <= 0 {
		cfg.CheckInterval = defaultServerUpdateInterval
	}
	if cfg.RetryInterval <= 0 {
		cfg.RetryInterval = defaultServerUpdateRetryInterval
	}
	currentVersion = strings.TrimPrefix(strings.TrimSpace(currentVersion), "v")
	initial := ServerUpdateStatus{
		Enabled:        cfg.Enabled,
		Status:         "disabled",
		CurrentVersion: currentVersion,
	}
	if cfg.Enabled {
		initial.Status = "checking"
	}
	return &serverUpdateChecker{
		cfg:            cfg,
		currentVersion: currentVersion,
		now:            time.Now,
		lastSerial:     -1,
		status:         initial,
	}
}

// snapshot returns the cached status without blocking on network I/O, and
// triggers a deduplicated background refresh when the cache is missing or stale.
func (c *serverUpdateChecker) snapshot() ServerUpdateStatus {
	if c == nil {
		return ServerUpdateStatus{Enabled: false, Status: "disabled"}
	}
	c.mu.Lock()
	if !c.cfg.Enabled {
		st := c.status
		c.mu.Unlock()
		return st
	}
	stale := !c.checked || c.isStaleLocked(c.now())
	shouldFetch := stale && !c.checking
	if shouldFetch {
		c.checking = true
		if !c.checked {
			c.status.Status = "checking"
		}
	}
	st := c.status
	c.mu.Unlock()
	if shouldFetch {
		go c.runFetch(context.Background())
	}
	return st
}

// checkNow performs a synchronous (single-flight deduplicated) check when
// update checking is enabled. When disabled it makes no network requests.
func (c *serverUpdateChecker) checkNow(ctx context.Context) ServerUpdateStatus {
	if c == nil {
		return ServerUpdateStatus{Enabled: false, Status: "disabled"}
	}
	c.mu.Lock()
	if !c.cfg.Enabled {
		st := c.status
		c.mu.Unlock()
		return st
	}
	ch := make(chan ServerUpdateStatus, 1)
	c.waiters = append(c.waiters, ch)
	shouldFetch := !c.checking
	if shouldFetch {
		c.checking = true
	}
	c.mu.Unlock()
	if shouldFetch {
		go c.runFetch(context.Background())
	}
	select {
	case st := <-ch:
		return st
	case <-ctx.Done():
		c.mu.Lock()
		st := c.status
		c.mu.Unlock()
		return st
	}
}

func (c *serverUpdateChecker) isStaleLocked(now time.Time) bool {
	if c.lastChecked.IsZero() {
		return true
	}
	ttl := c.cfg.CheckInterval
	if !c.lastSuccess {
		ttl = c.cfg.RetryInterval
	}
	return now.Sub(c.lastChecked) >= ttl
}

func (c *serverUpdateChecker) runFetch(ctx context.Context) {
	feed, err := appupdate.FetchSignedFeed(ctx, c.cfg.HTTPClient, c.cfg.FeedURLs, c.cfg.FeedKey, c.cfg.Grace)
	checkedAt := c.now()

	c.mu.Lock()
	defer func() {
		st := c.status
		waiters := c.waiters
		c.waiters = nil
		c.checking = false
		c.mu.Unlock()
		for _, ch := range waiters {
			ch <- st
		}
	}()

	c.checked = true
	c.lastChecked = checkedAt
	if err != nil || feed == nil || feed.Serial < c.lastSerial {
		c.lastSuccess = false
		if !c.status.UpdateAvailable {
			c.status = ServerUpdateStatus{
				Enabled:        true,
				Status:         "unavailable",
				CurrentVersion: c.currentVersion,
				CheckedAt:      checkedAt.Unix(),
			}
		} else {
			c.status.CheckedAt = checkedAt.Unix()
		}
		return
	}

	c.lastSerial = feed.Serial
	c.lastSuccess = true
	c.status = evaluateServerFeed(feed, c.currentVersion, checkedAt)
}

func evaluateServerFeed(feed *appupdate.SignedFeed, currentVersion string, checkedAt time.Time) ServerUpdateStatus {
	withdrawn := make(map[string]bool)
	for _, raw := range feed.Yanked {
		v := strings.TrimPrefix(strings.TrimSpace(raw), "v")
		if validAppVersion(v) {
			withdrawn[v] = true
		}
	}
	for _, rel := range feed.Releases {
		if rel.Yanked && !rel.Draft && strings.HasPrefix(rel.TagName, "v") {
			v := strings.TrimPrefix(rel.TagName, "v")
			if validAppVersion(v) {
				withdrawn[v] = true
			}
		}
	}

	var newest *appupdate.FeedRelease
	var newestVer string
	for i := range feed.Releases {
		rel := &feed.Releases[i]
		if rel.Draft || rel.Prerelease || rel.Yanked || !strings.HasPrefix(rel.TagName, "v") {
			continue
		}
		ver := strings.TrimPrefix(rel.TagName, "v")
		if !validAppVersion(ver) || withdrawn[ver] || !hasServerAsset(rel.Assets) {
			continue
		}
		if newest == nil || compareAppVersion(ver, newestVer) > 0 {
			newest = rel
			newestVer = ver
		}
	}

	status := ServerUpdateStatus{
		Enabled:        true,
		CurrentVersion: currentVersion,
		CheckedAt:      checkedAt.Unix(),
	}
	if newest == nil {
		if validAppVersion(currentVersion) {
			status.Status = "current"
		} else {
			status.Status = "unknown_version"
		}
		return status
	}

	pageTpl := defaultServerReleasePageTemplate
	if len(feed.Pages) > 0 {
		pageTpl = feed.Pages[0]
	}
	status.LatestVersion = newestVer
	status.LatestTag = newest.TagName
	status.ReleaseURL = strings.ReplaceAll(pageTpl, "{tag}", newest.TagName)
	notes := strings.TrimSpace(newest.Body)
	if len(notes) > maxServerUpdateNotesBytes {
		notes = notes[:maxServerUpdateNotesBytes]
	}
	status.Notes = notes

	if !validAppVersion(currentVersion) {
		status.Status = "unknown_version"
		return status
	}
	if compareAppVersion(newestVer, currentVersion) > 0 {
		status.Status = "available"
		status.UpdateAvailable = true
	} else {
		status.Status = "current"
	}
	return status
}

func hasServerAsset(assets []appupdate.FeedAsset) bool {
	for _, asset := range assets {
		if strings.HasPrefix(asset.Name, "open-remote-server-") {
			return true
		}
	}
	return false
}
