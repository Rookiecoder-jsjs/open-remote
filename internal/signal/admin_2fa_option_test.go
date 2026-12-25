// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"net/http/httptest"
	"testing"
	"time"
)

func TestAdminTwoFactorCanBeOptional(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store, AdminEmails: ParseAdminEmails("admin@example.com"),
		AdminWithout2FA: true, MaxSession: time.Hour}))
	defer server.Close()
	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	user := seedAccountSession(t, store, server.URL, Credentials{User: "user@example.com", Password: "user pass 1"})

	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, nil)
	adminRequest(t, server.URL, "GET", "/admin/api/overview", "", 401, nil)
	adminRequest(t, server.URL, "GET", "/admin/api/overview", user.Token, 403, nil)
	var config map[string]any
	adminRequest(t, server.URL, "GET", "/admin/api/config", admin.Token, 200, &config)
	if config["adminRequire2FA"] != false {
		t.Fatal("optional policy missing from admin configuration")
	}

	// A QR login still works for the app, but doesn't authenticate the console.
	var pending qrCredentials
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/start", "", qrDevice{Name: "Desk", Platform: "windows"}, 201, &pending)
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/approve", admin.Token, qrCredentials{Code: pending.Code}, 204, nil)
	var desktop AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/claim", "", pending, 200, &desktop)
	accountRequest(t, server.URL, "GET", "/api/account", desktop.Token, nil, 200, nil)
	var failure apiError
	adminRequest(t, server.URL, "GET", "/admin/api/me", desktop.Token, 403, &failure)
	if failure.Code != "admin_password_required" {
		t.Fatalf("got %+v", failure)
	}

	// Once an administrator turns it on, only a verified session gets in.
	_, _, verified := enableTwoFactorForTest(t, server.URL, admin.Token)
	adminRequest(t, server.URL, "GET", "/admin/api/overview", verified.Token, 200, nil)
	current, ok := store.authenticate("Bearer " + verified.Token)
	if !ok {
		t.Fatal("verified session not accepted")
	}
	unverified, err := store.createSessionFrom("admin@example.com", nil, current.Version, "", sessionPassword)
	if err != nil {
		t.Fatal(err)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", unverified.Token, 403, &failure)
	if failure.Code != "admin_2fa_required" {
		t.Fatalf("got %+v", failure)
	}
}
