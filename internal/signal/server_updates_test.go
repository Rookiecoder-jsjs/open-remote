// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func signTestFeed(t *testing.T, private ed25519.PrivateKey, payload map[string]any) []byte {
	t.Helper()
	rawPayload, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	envelope, err := json.Marshal(map[string]any{
		"payload":   string(rawPayload),
		"signature": ed25519.Sign(private, rawPayload),
	})
	if err != nil {
		t.Fatal(err)
	}
	return envelope
}

func TestAdminServerUpdateAvailableAndFiltering(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)

	var serial atomic.Int64
	serial.Store(10)
	feedServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data := signTestFeed(t, private, map[string]any{
			"serial": serial.Load(),
			"pages":  []string{"https://cnb.cool/openremote-app/open-remote-release/-/releases/tag/{tag}"},
			"yanked": []string{"v0.4.2"},
			"releases": []map[string]any{
				{
					"tag_name":   "v0.5.0",
					"prerelease": true,
					"body":       "Preview build",
					"assets":     []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
				{
					"tag_name": "v0.4.3",
					"body":     "Client only release",
					"assets":   []map[string]string{{"name": "open-remote-windows-x64.zip"}},
				},
				{
					"tag_name": "v0.4.2",
					"body":     "Withdrawn release",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
				{
					"tag_name": "v0.4.1",
					"body":     "**自建服务器**\n- 新增后台更新提示",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
			},
		})
		w.Write(data)
	}))
	defer feedServer.Close()

	store := accountsForTest(t)
	handler := NewServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
		Compatibility: Compatibility{
			ServerVersion: "0.4.0",
		},
		ServerUpdate: ServerUpdateConfig{
			Enabled:    true,
			FeedURLs:   []string{feedServer.URL},
			FeedKey:    key,
			HTTPClient: feedServer.Client(),
			Grace:      50 * time.Millisecond,
		},
	})
	server := httptest.NewServer(handler)
	defer server.Close()

	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)
	member := seedAccountSession(t, store, server.URL, Credentials{User: "user@example.com", Password: "user pass 1"})

	// Non-admin and unauthenticated callers are denied.
	accountRequest(t, server.URL, "POST", "/admin/api/update-check", "", nil, 401, nil)
	accountRequest(t, server.URL, "POST", "/admin/api/update-check", member.Token, nil, 403, nil)

	var checked ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &checked)
	if !checked.Enabled || checked.Status != "available" || !checked.UpdateAvailable {
		t.Fatalf("expected available update, got %+v", checked)
	}
	if checked.CurrentVersion != "0.4.0" || checked.LatestVersion != "0.4.1" || checked.LatestTag != "v0.4.1" {
		t.Fatalf("unexpected versions: %+v", checked)
	}
	wantURL := "https://cnb.cool/openremote-app/open-remote-release/-/releases/tag/v0.4.1"
	if checked.ReleaseURL != wantURL {
		t.Fatalf("expected releaseUrl %q, got %q", wantURL, checked.ReleaseURL)
	}
	if checked.Notes != "**自建服务器**\n- 新增后台更新提示" {
		t.Fatalf("unexpected notes: %q", checked.Notes)
	}

	// Overview and config both expose the cached update status.
	var overview struct {
		ServerUpdate ServerUpdateStatus `json:"serverUpdate"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, &overview)
	if !overview.ServerUpdate.UpdateAvailable || overview.ServerUpdate.LatestVersion != "0.4.1" {
		t.Fatalf("overview missing update status: %+v", overview.ServerUpdate)
	}
	var cfg struct {
		ServerUpdate ServerUpdateStatus `json:"serverUpdate"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/config", admin.Token, 200, &cfg)
	if !cfg.ServerUpdate.UpdateAvailable || cfg.ServerUpdate.LatestVersion != "0.4.1" {
		t.Fatalf("config missing update status: %+v", cfg.ServerUpdate)
	}

	// Older serial cannot replace newer verified state.
	serial.Store(5)
	var afterRollback ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &afterRollback)
	if !afterRollback.UpdateAvailable || afterRollback.LatestVersion != "0.4.1" {
		t.Fatalf("older serial must keep prior available notice, got %+v", afterRollback)
	}
}

func TestAdminServerUpdateCurrentUnknownUnavailableAndDisabled(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)

	var hits atomic.Int32
	feedServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.URL.Path == "/fail" {
			http.Error(w, "down", 503)
			return
		}
		w.Write(signTestFeed(t, private, map[string]any{
			"serial": 2,
			"releases": []map[string]any{
				{
					"tag_name": "v0.4.1",
					"body":     "Release notes",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-arm64.tar.gz"}},
				},
			},
		}))
	}))
	defer feedServer.Close()

	runCase := func(version string, enabled bool, path string) ServerUpdateStatus {
		t.Helper()
		store := accountsForTest(t)
		handler := NewServer(ServerConfig{
			Accounts:    store,
			AdminEmails: []string{"admin@example.com"},
			Compatibility: Compatibility{
				ServerVersion: version,
			},
			ServerUpdate: ServerUpdateConfig{
				Enabled:    enabled,
				FeedURLs:   []string{feedServer.URL + path},
				FeedKey:    key,
				HTTPClient: feedServer.Client(),
				Grace:      50 * time.Millisecond,
			},
		})
		server := httptest.NewServer(handler)
		defer server.Close()
		admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
		_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)
		var st ServerUpdateStatus
		adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &st)
		return st
	}

	// Disabled makes zero outbound requests.
	disabled := runCase("0.4.0", false, "/ok")
	if disabled.Enabled || disabled.Status != "disabled" || disabled.UpdateAvailable {
		t.Fatalf("unexpected disabled status: %+v", disabled)
	}
	if hits.Load() != 0 {
		t.Fatalf("disabled checker made %d outbound requests", hits.Load())
	}

	// Up-to-date.
	current := runCase("0.4.1", true, "/ok")
	if !current.Enabled || current.Status != "current" || current.UpdateAvailable || current.LatestVersion != "0.4.1" {
		t.Fatalf("unexpected current status: %+v", current)
	}

	// Unknown / non-semver build version does not falsely claim updateAvailable.
	unknown := runCase("dev", true, "/ok")
	if unknown.Status != "unknown_version" || unknown.UpdateAvailable || unknown.LatestVersion != "0.4.1" {
		t.Fatalf("unexpected unknown_version status: %+v", unknown)
	}

	// Unreachable feed.
	unavailable := runCase("0.4.0", true, "/fail")
	if unavailable.Status != "unavailable" || unavailable.UpdateAvailable {
		t.Fatalf("unexpected unavailable status: %+v", unavailable)
	}
}
