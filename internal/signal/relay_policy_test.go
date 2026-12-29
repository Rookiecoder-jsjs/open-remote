// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

func seedFastUser(t *testing.T, store *AccountStore, email string) {
	t.Helper()
	email = canonicalUser(email)
	rec := credentialRecord{Email: email, Salt: []byte("salt"), Hash: []byte("hash"), CreatedAt: time.Now().Unix()}
	if err := atomicJSON(store.userFile(email), rec); err != nil {
		t.Fatal(err)
	}
}

func seedFastSession(t *testing.T, store *AccountStore, email string, device *LoginDevice) AccountSession {
	t.Helper()
	email = canonicalUser(email)
	if exists, err := store.exists(email); err != nil {
		t.Fatal(err)
	} else if !exists {
		seedFastUser(t, store, email)
	}
	sess, err := store.createSessionFrom(email, device, "", "127.0.0.1", sessionPassword)
	if err != nil {
		t.Fatal(err)
	}
	return sess
}

func TestWithoutTURNStripsTURN(t *testing.T) {
	in := []ICEServer{
		{URLs: []string{"stun:stun.example:3478", "turn:turn.example:3478?transport=udp"}, Username: "u", Credential: "c"},
		{URLs: []string{"turns:turn.example:5349"}},
		{URLs: []string{"stun:other.example:3478"}},
	}
	out := withoutTURN(in)
	if len(out) != 2 {
		t.Fatalf("expected 2 servers, got %d: %#v", len(out), out)
	}
	if len(out[0].URLs) != 1 || out[0].URLs[0] != "stun:stun.example:3478" {
		t.Fatalf("first server = %#v", out[0])
	}
	if out[0].Username != "" || out[0].Credential != "" {
		t.Fatalf("TURN credentials leaked: %#v", out[0])
	}
	if len(out[1].URLs) != 1 || out[1].URLs[0] != "stun:other.example:3478" {
		t.Fatalf("second server = %#v", out[1])
	}
}

func TestRelayPolicyStoreAndFailClosed(t *testing.T) {
	dir := t.TempDir()
	store, err := OpenAccounts(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.register(Credentials{User: "a@example.com", Password: "test password 001"}); err != nil {
		t.Fatal(err)
	}
	seedFastUser(t, store, "b@example.com")
	if got := store.RelayPolicy(); got.Mode != RelayPolicyAuto || len(got.Users) != 0 {
		t.Fatalf("default policy = %+v", got)
	}
	saved, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{"B@example.com", "a@example.com", "b@example.com"}})
	if err != nil {
		t.Fatal(err)
	}
	if saved.Mode != RelayPolicyWhitelist || len(saved.Users) != 2 || saved.Users[0] != "a@example.com" || saved.Users[1] != "b@example.com" {
		t.Fatalf("saved policy = %+v", saved)
	}
	// Mutating the returned slice must not mutate cached state.
	saved.Users[0] = "mutated@example.com"
	if cached := store.RelayPolicy(); cached.Users[0] != "a@example.com" {
		t.Fatalf("cached policy mutated: %+v", cached)
	}

	// Reload from disk.
	reopened, err := OpenAccounts(dir)
	if err != nil {
		t.Fatal(err)
	}
	if got := reopened.RelayPolicy(); got.Mode != RelayPolicyWhitelist || len(got.Users) != 2 {
		t.Fatalf("reopened policy = %+v", got)
	}

	// Disabled mode keeps the saved user list intact.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyDisabled, Users: []string{"a@example.com"}}); err != nil {
		t.Fatal(err)
	}
	if got := store.RelayPolicy(); got.Mode != RelayPolicyDisabled || len(got.Users) != 1 {
		t.Fatalf("disabled policy = %+v", got)
	}

	// Validation errors wrap errInvalidRelayPolicy.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: "bogus"}); !errors.Is(err, errInvalidRelayPolicy) {
		t.Fatalf("invalid mode err = %v", err)
	}
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{"missing@example.com"}}); !errors.Is(err, errInvalidRelayPolicy) {
		t.Fatalf("missing account err = %v", err)
	}
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{"not-an-email"}}); !errors.Is(err, errInvalidRelayPolicy) {
		t.Fatalf("invalid email err = %v", err)
	}

	// Legacy relay-list.json is migrated cleanly on startup when relay-policy.json is absent.
	legacyDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(legacyDir, legacyRelayListFileName), []byte(`{"mode":"whitelist","users":["A@example.com"]}`), 0600); err != nil {
		t.Fatal(err)
	}
	legacyStore, err := OpenAccounts(legacyDir)
	if err != nil {
		t.Fatal(err)
	}
	if got := legacyStore.RelayPolicy(); got.Mode != RelayPolicyWhitelist || len(got.Users) != 1 || got.Users[0] != "a@example.com" {
		t.Fatalf("legacy policy = %+v", got)
	}

	// Corrupted or unknown mode policy file must fail closed to disabled.
	corruptDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(corruptDir, relayPolicyFileName), []byte(`{not-json`), 0600); err != nil {
		t.Fatal(err)
	}
	corruptStore, err := OpenAccounts(corruptDir)
	if err != nil {
		t.Fatal(err)
	}
	if got := corruptStore.RelayPolicy(); got.Mode != RelayPolicyDisabled {
		t.Fatalf("corrupt policy must fail closed, got %+v", got)
	}
	if err := os.WriteFile(filepath.Join(corruptDir, relayPolicyFileName), []byte(`{"mode":"unexpected","users":[]}`), 0600); err != nil {
		t.Fatal(err)
	}
	corruptStore, err = OpenAccounts(corruptDir)
	if err != nil {
		t.Fatal(err)
	}
	if got := corruptStore.RelayPolicy(); got.Mode != RelayPolicyDisabled {
		t.Fatalf("unknown mode must fail closed, got %+v", got)
	}

	// Concurrent reads and writes must be race-free.
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				if id%2 == 0 {
					_, _ = store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{"a@example.com"}})
				} else {
					_ = store.RelayPolicy()
				}
			}
		}(i)
	}
	wg.Wait()
}

func TestRelayPolicyPurgeOnDeleteAccount(t *testing.T) {
	store := accountsForTest(t)
	const (
		adminEmail = "admin@example.com"
		alice      = "alice@example.com"
		bob        = "bob@example.com"
	)
	adminSession := seedFastSession(t, store, adminEmail, nil)
	seedFastUser(t, store, alice)
	seedFastUser(t, store, bob)
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{alice}}); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(NewServer(ServerConfig{Accounts: store, AdminEmails: []string{adminEmail}, AdminWithout2FA: true}))
	defer srv.Close()

	// Deleting alice must strip her from relay-policy.json.
	adminRequest(t, srv.URL, "DELETE", "/admin/api/accounts/"+alice, adminSession.Token, 204, nil)
	if got := store.RelayPolicy(); got.Mode != RelayPolicyWhitelist || len(got.Users) != 0 {
		t.Fatalf("deleted user remained in relay policy: %+v", got)
	}
	// Subsequent updates (e.g. adding bob) must succeed cleanly.
	var updated RelayPolicy
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", adminSession.Token, RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{bob}}, 200, &updated)
	if len(updated.Users) != 1 || updated.Users[0] != bob {
		t.Fatalf("updated policy = %+v", updated)
	}
	// Re-registering alice must NOT inherit whitelist membership.
	seedFastUser(t, store, alice)
	if got := store.RelayPolicy(); len(got.Users) != 1 || got.Users[0] != bob {
		t.Fatalf("re-registered user inherited relay policy: %+v", got)
	}
}

func TestAdminRelayPolicyEndpointAuthAndValidation(t *testing.T) {
	store := accountsForTest(t)
	const (
		adminEmail = "admin@example.com"
		member     = "member@example.com"
	)
	adminSession := seedFastSession(t, store, adminEmail, nil)
	memberSession := seedFastSession(t, store, member, nil)
	srv := httptest.NewServer(NewServer(ServerConfig{Accounts: store, AdminEmails: []string{adminEmail}, AdminWithout2FA: true}))
	defer srv.Close()

	// Unauthenticated and non-admin requests are rejected by adminHandler.
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", "", RelayPolicy{Mode: RelayPolicyDisabled}, 401, nil)
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", memberSession.Token, RelayPolicy{Mode: RelayPolicyDisabled}, 403, nil)

	// Valid PUT updates /admin/api/config and writes a filterable audit record.
	var saved RelayPolicy
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", adminSession.Token, RelayPolicy{Mode: RelayPolicyBlacklist, Users: []string{member}}, 200, &saved)
	if saved.Mode != RelayPolicyBlacklist || len(saved.Users) != 1 || saved.Users[0] != member {
		t.Fatalf("saved = %+v", saved)
	}
	var cfg struct {
		RelayPolicy RelayPolicy `json:"relayPolicy"`
	}
	adminRequest(t, srv.URL, "GET", "/admin/api/config", adminSession.Token, 200, &cfg)
	if cfg.RelayPolicy.Mode != RelayPolicyBlacklist || len(cfg.RelayPolicy.Users) != 1 || cfg.RelayPolicy.Users[0] != member {
		t.Fatalf("config relayPolicy = %+v", cfg.RelayPolicy)
	}
	var events struct {
		Events []AuditEvent `json:"events"`
		Total  int          `json:"total"`
	}
	adminRequest(t, srv.URL, "GET", "/admin/api/events?type=admin_relay_policy", adminSession.Token, 200, &events)
	if events.Total != 1 || events.Events[0].Detail != "mode=blacklist accounts=1" {
		t.Fatalf("audit events = %+v", events)
	}

	// Validation & unknown JSON fields return 400.
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", adminSession.Token, map[string]any{"mode": "bogus"}, 400, nil)
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", adminSession.Token, map[string]any{"mode": "auto", "extra": true}, 400, nil)
	adminRequestBody(t, srv.URL, "PUT", "/admin/api/config/relay-policy", adminSession.Token, RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{"missing@example.com"}}, 400, nil)
}

func TestRelayPolicySessions(t *testing.T) {
	for _, test := range []struct {
		name         string
		relayOnly    bool
		relayOff     bool
		viewerRelay  bool
		mode         string
		listed       bool
		noTURN       bool
		wantForce    bool
		wantTURN     bool
		wantEarlyErr bool
		wantLateErr  bool
		wantErrCode  string
	}{
		// Auto (default): everyone may use relay; CLI switches still govern.
		{"auto default allows relay without forcing", false, false, false, RelayPolicyAuto, false, false, false, true, false, false, ""},
		{"auto with hard disable-relay strips TURN", false, true, false, RelayPolicyAuto, false, false, false, false, false, false, ""},
		{"auto with relay-only forces relay", true, false, false, RelayPolicyAuto, false, false, true, true, false, false, ""},
		{"auto with relay-only rejects missing TURN", true, false, false, RelayPolicyAuto, false, true, false, false, false, true, sigproto.ErrRelayDisabled},
		// Hard CLI -disable-relay cannot be overridden by whitelist or blacklist.
		{"hard disable-relay overrides whitelist", false, true, false, RelayPolicyWhitelist, true, false, false, false, false, false, ""},
		{"hard disable-relay overrides blacklist", false, true, false, RelayPolicyBlacklist, false, false, false, false, false, false, ""},
		{"hard disable-relay rejects explicit relay request early", false, true, true, RelayPolicyWhitelist, true, false, false, false, true, false, sigproto.ErrRelayDisabled},
		// Runtime disabled mode blocks TURN for everyone without restarting.
		{"disabled mode strips TURN for listed account", false, false, false, RelayPolicyDisabled, true, false, false, false, false, false, ""},
		{"disabled mode rejects explicit relay request early", false, false, true, RelayPolicyDisabled, true, false, false, false, true, false, sigproto.ErrRelayDisabled},
		{"disabled mode with relay-only rejects early", true, false, false, RelayPolicyDisabled, true, false, false, false, true, false, sigproto.ErrRelayDisabled},
		// Whitelist: listed accounts may relay (not forced unless relay-only); unlisted are direct-only.
		{"whitelist listed allows relay without forcing", false, false, false, RelayPolicyWhitelist, true, false, false, true, false, false, ""},
		{"whitelist listed preserves global relay-only", true, false, false, RelayPolicyWhitelist, true, false, true, true, false, false, ""},
		{"whitelist listed honors explicit relay request", false, false, true, RelayPolicyWhitelist, true, false, true, true, false, false, ""},
		{"whitelist listed rejects missing TURN when relay requested", false, false, true, RelayPolicyWhitelist, true, true, false, false, false, true, sigproto.ErrRelayDisabled},
		{"whitelist unlisted strips TURN", false, false, false, RelayPolicyWhitelist, false, false, false, false, false, false, ""},
		{"whitelist unlisted rejects explicit relay request early", false, false, true, RelayPolicyWhitelist, false, false, false, false, true, false, sigproto.ErrRelayDisabled},
		{"whitelist unlisted with global relay-only rejects early", true, false, false, RelayPolicyWhitelist, false, false, false, false, true, false, sigproto.ErrRelayDisabled},
		// Blacklist: listed accounts are direct-only; unlisted may relay (preserving relay-only).
		{"blacklist listed strips TURN", false, false, false, RelayPolicyBlacklist, true, false, false, false, false, false, ""},
		{"blacklist listed rejects explicit relay request early", false, false, true, RelayPolicyBlacklist, true, false, false, false, true, false, sigproto.ErrRelayDisabled},
		{"blacklist listed with global relay-only rejects early", true, false, false, RelayPolicyBlacklist, true, false, false, false, true, false, sigproto.ErrRelayDisabled},
		{"blacklist unlisted allows relay without forcing", false, false, false, RelayPolicyBlacklist, false, false, false, true, false, false, ""},
		{"blacklist unlisted preserves global relay-only", true, false, false, RelayPolicyBlacklist, false, false, true, true, false, false, ""},
		{"blacklist unlisted honors explicit relay request", false, false, true, RelayPolicyBlacklist, false, false, true, true, false, false, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := accountsForTest(t)
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			ice := func(time.Time) []ICEServer {
				if test.noTURN {
					return []ICEServer{{URLs: []string{"stun:127.0.0.1:3478"}}}
				}
				return []ICEServer{
					{URLs: []string{"stun:127.0.0.1:3478"}},
					{URLs: []string{"turn:127.0.0.1:3478?transport=udp"}, Username: "u", Credential: "p"},
				}
			}
			handler := NewServer(ServerConfig{Accounts: store, RelayOnly: test.relayOnly, RelayDisabled: test.relayOff, IssueICE: ice})
			var handlers sync.WaitGroup
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				handlers.Add(1)
				defer handlers.Done()
				handler.ServeHTTP(w, r)
			}))
			var conns []*websocket.Conn
			t.Cleanup(func() {
				for _, conn := range conns {
					conn.CloseNow()
				}
				server.Close()
				handlers.Wait()
			})
			const (
				user  = "relay-test@example.com"
				other = "other@example.com"
			)
			phoneID := strings.Repeat("a", 32)
			hostID := strings.Repeat("b", 32)
			phone := seedFastSession(t, store, user, &LoginDevice{ID: phoneID, Name: "Phone", Platform: "android"})
			desktop := seedFastSession(t, store, user, &LoginDevice{ID: hostID, Name: "Desktop", Platform: "linux"})
			seedFastUser(t, store, other)
			users := []string{other}
			if test.listed {
				users = []string{user}
			}
			if _, err := store.SetRelayPolicy(RelayPolicy{Mode: test.mode, Users: users}); err != nil {
				t.Fatal(err)
			}

			dial := func(role, token string) *websocket.Conn {
				conn, err := DialAuthorized(ctx, server.URL, role, token)
				if err != nil {
					t.Fatal(err)
				}
				conns = append(conns, conn)
				return conn
			}
			send := func(conn *websocket.Conn, msg Message) {
				t.Helper()
				if err := Write(ctx, conn, msg); err != nil {
					t.Fatal(err)
				}
			}
			read := func(conn *websocket.Conn, kind string) Message {
				t.Helper()
				msg, err := Read(ctx, conn)
				if err != nil || msg.Kind != kind {
					t.Fatalf("got %+v, expected %q: %v", msg, kind, err)
				}
				return msg
			}
			phoneDevice := Device{ID: phoneID, Name: "Phone", Platform: "android"}
			hostDevice := Device{ID: hostID, Name: "Desktop", Platform: "linux", Accepts: true, AppVersion: "0.4.2"}
			presence := dial("account/presence", phone.Token)
			send(presence, Message{Kind: "register", Device: &phoneDevice})
			read(presence, "ready")
			desktopPresence := dial("account/presence", desktop.Token)
			appDevice := hostDevice
			appDevice.Accepts = false
			send(desktopPresence, Message{Kind: "register", Device: &appDevice})
			read(desktopPresence, "ready")
			host := dial("account/host", desktop.Token)
			send(host, Message{Kind: "register", Device: &hostDevice})
			read(host, "ready")

			viewer := dial("controller", phone.Token)
			send(viewer, Message{Kind: "join", Target: hostID, Source: phoneDevice.ID, Mode: ModeControl, RelayOnly: test.viewerRelay})
			if test.wantEarlyErr {
				response := read(viewer, "error")
				if test.wantErrCode != "" && response.ErrorCode != test.wantErrCode {
					t.Fatalf("error code = %q, want %q: %+v", response.ErrorCode, test.wantErrCode, response)
				}
				return
			}
			read(viewer, "waiting")
			read(host, "request")
			send(host, Message{Kind: "approval", Mode: ModeControl})
			if test.wantLateErr {
				for _, peer := range []*websocket.Conn{viewer, host} {
					response := read(peer, "error")
					if test.wantErrCode != "" && response.ErrorCode != test.wantErrCode {
						t.Fatalf("error code = %q, want %q: %+v", response.ErrorCode, test.wantErrCode, response)
					}
				}
				return
			}
			hostAccepted := read(host, "accepted")
			viewerAccepted := read(viewer, "accepted")
			for name, accepted := range map[string]Message{"host": hostAccepted, "viewer": viewerAccepted} {
				if accepted.RelayOnly != test.wantForce {
					t.Fatalf("%s RelayOnly = %v, want %v", name, accepted.RelayOnly, test.wantForce)
				}
				if got := sigproto.HasTURN(accepted.ICEServers); got != test.wantTURN {
					t.Fatalf("%s HasTURN = %v, want %v: %+v", name, got, test.wantTURN, accepted.ICEServers)
				}
			}
		})
	}
}

func TestRelayPolicyPairingCodeAndAssistanceRules(t *testing.T) {
	store := accountsForTest(t)
	const (
		helper = "helper@example.com"
		target = "target@example.com"
	)
	seedFastUser(t, store, helper)
	seedFastUser(t, store, target)
	_, b := newServer(ServerConfig{Accounts: store})

	// Anonymous pairing-code session (empty viewer and host user).
	anon := joinRequest{}
	// Cross-account assistance session (helper controls target).
	assist := joinRequest{
		viewerIdentity: identity{User: helper},
		hostUser:       target,
		assist:         true,
	}

	// Whitelist containing only target: helper (viewer) is not listed, anon is not listed.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{target}}); err != nil {
		t.Fatal(err)
	}
	if ok, _ := b.relayAllowed(anon); ok {
		t.Fatal("anonymous session must be denied in whitelist mode")
	}
	if ok, _ := b.relayAllowed(assist); ok {
		t.Fatal("assistance with unlisted viewer must be denied in whitelist mode")
	}
	// Whitelist containing helper: viewer is listed -> allowed.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: []string{helper}}); err != nil {
		t.Fatal(err)
	}
	if ok, _ := b.relayAllowed(assist); !ok {
		t.Fatal("assistance with whitelisted viewer must be allowed")
	}

	// Blacklist containing target (host): denied even though helper (viewer) is not listed.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyBlacklist, Users: []string{target}}); err != nil {
		t.Fatal(err)
	}
	if ok, _ := b.relayAllowed(assist); ok {
		t.Fatal("assistance with blacklisted host must be denied")
	}
	if ok, _ := b.relayAllowed(anon); !ok {
		t.Fatal("anonymous session follows default allow in blacklist mode")
	}

	// Disabled mode denies everyone.
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyDisabled}); err != nil {
		t.Fatal(err)
	}
	if ok, _ := b.relayAllowed(anon); ok {
		t.Fatal("anonymous session must be denied in disabled mode")
	}
	if ok, _ := b.relayAllowed(assist); ok {
		t.Fatal("assistance must be denied in disabled mode")
	}
}

func TestRelayPolicyDirectTimeoutNamed(t *testing.T) {
	defer func(d time.Duration) { directTimeout = d }(directTimeout)
	directTimeout = 300 * time.Millisecond

	store := accountsForTest(t)
	ice := func(time.Time) []ICEServer {
		return []ICEServer{
			{URLs: []string{"stun:127.0.0.1:3478"}},
			{URLs: []string{"turn:127.0.0.1:3478?transport=udp"}, Username: "u", Credential: "p"},
		}
	}
	handler := NewServer(ServerConfig{Accounts: store, IssueICE: ice})
	var handlers sync.WaitGroup
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlers.Add(1)
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	}))
	t.Cleanup(func() { server.Close(); handlers.Wait() })

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	const user = "direct-policy@example.com"
	phoneID := strings.Repeat("c", 32)
	hostID := strings.Repeat("d", 32)
	phone := seedFastSession(t, store, user, &LoginDevice{ID: phoneID, Name: "Phone", Platform: "ios"})
	desktop := seedFastSession(t, store, user, &LoginDevice{ID: hostID, Name: "Desktop", Platform: "windows"})
	if _, err := store.SetRelayPolicy(RelayPolicy{Mode: RelayPolicyWhitelist, Users: nil}); err != nil {
		t.Fatal(err)
	}
	dial := func(role, token string) *websocket.Conn {
		conn, err := DialAuthorized(ctx, server.URL, role, token)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.CloseNow() })
		return conn
	}
	phoneDevice := Device{ID: phoneID, Name: "Phone", Platform: "ios"}
	hostDevice := Device{ID: hostID, Name: "Desktop", Platform: "windows", Accepts: true, AppVersion: "0.4.2"}
	for _, item := range []struct {
		role, token string
		dev         Device
	}{
		{"account/presence", phone.Token, phoneDevice},
		{"account/presence", desktop.Token, Device{ID: hostID, Name: "Desktop", Platform: "windows", AppVersion: "0.4.2"}},
		{"account/host", desktop.Token, hostDevice},
	} {
		conn := dial(item.role, item.token)
		if err := Write(ctx, conn, Message{Kind: "register", Device: &item.dev}); err != nil {
			t.Fatal(err)
		}
		if msg, err := Read(ctx, conn); err != nil || msg.Kind != "ready" {
			t.Fatalf("register %s: %+v %v", item.role, msg, err)
		}
		if item.role == "account/host" {
			host := conn
			viewer := dial("controller", phone.Token)
			if err := Write(ctx, viewer, Message{Kind: "join", Target: hostID, Source: phoneDevice.ID, Mode: ModeControl}); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, viewer); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, host); err != nil {
				t.Fatal(err)
			}
			if err := Write(ctx, host, Message{Kind: "approval", Mode: ModeControl}); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, host); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, viewer); err != nil {
				t.Fatal(err)
			}
			if err := Write(ctx, host, Message{Kind: "offer", SDP: "v=0"}); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, viewer); err != nil {
				t.Fatal(err)
			}
			if err := Write(ctx, viewer, Message{Kind: "answer", SDP: "v=0"}); err != nil {
				t.Fatal(err)
			}
			if _, err := Read(ctx, host); err != nil {
				t.Fatal(err)
			}
			end, err := Read(ctx, viewer)
			if err != nil {
				t.Fatal(err)
			}
			if end.Kind != "end" || end.ErrorCode != sigproto.ErrHostFailed || end.Error != sigproto.DirectOnlyFailure {
				t.Fatalf("expected direct-only failure end, got %+v", end)
			}
		}
	}
}

func adminRequestBody(t *testing.T, base, method, path, token string, body any, wantStatus int, out any) {
	t.Helper()
	var reader *strings.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		reader = strings.NewReader(string(raw))
	} else {
		reader = strings.NewReader("")
	}
	req, err := http.NewRequest(method, base+path, reader)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != wantStatus {
		t.Fatalf("%s %s status = %d, want %d", method, path, resp.StatusCode, wantStatus)
	}
	if out != nil {
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			t.Fatal(err)
		}
	}
}
