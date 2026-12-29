// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestCompareAppVersion(t *testing.T) {
	if compareAppVersion("0.10.0", "0.4.0") <= 0 {
		t.Fatal("expected 0.10.0 > 0.4.0")
	}
	if compareAppVersion("0.3.4", "0.4.0") >= 0 {
		t.Fatal("expected 0.3.4 < 0.4.0")
	}
	if compareAppVersion("0.4.0", "0.4.0") != 0 {
		t.Fatal("expected equal versions to compare 0")
	}
	if compareAppVersion("", "0.1.0") >= 0 || compareAppVersion("0.1.0", "") <= 0 {
		t.Fatal("expected unknown version to sort below valid versions")
	}
}

func TestAdminDeviceAndOverviewVersions(t *testing.T) {
	store := accountsForTest(t)
	handler := NewServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
		Compatibility: Compatibility{
			ServerVersion:     "0.4.0",
			MinimumController: "0.3.0",
			MinimumHost:       "0.3.1",
			ForceHostUpdate:   true,
		},
	})
	var handlers sync.WaitGroup
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlers.Add(1)
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	}))
	var conns []*websocket.Conn
	defer func() {
		for _, c := range conns {
			c.CloseNow()
		}
		server.Close()
		handlers.Wait()
	}()

	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	loginDevice := func(user, id, name, platform string) AccountSession {
		t.Helper()
		return seedAccountSession(t, store, server.URL, Credentials{
			User: user, Password: "user pass 1",
			Device: &LoginDevice{ID: id, Name: name, Platform: platform},
		})
	}
	macID := strings.Repeat("a", 32)
	winID := strings.Repeat("b", 32)
	oldID := strings.Repeat("c", 32)
	offID := strings.Repeat("d", 32)

	macSess := loginDevice("alice@example.com", macID, "Alice Mac", "macos")
	var winSess, oldSess, offSess AccountSession
	for _, item := range []struct {
		dst      *AccountSession
		id, name string
		platform string
	}{
		{&winSess, winID, "Alice PC", "windows"},
		{&oldSess, oldID, "Legacy Phone", "android"},
		{&offSess, offID, "Offline Linux", "linux"},
	} {
		accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{
			User: "alice@example.com", Password: "user pass 1",
			Device: &LoginDevice{ID: item.id, Name: item.name, Platform: item.platform},
		}, 200, item.dst)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	register := func(role string, sess AccountSession, dev Device) *websocket.Conn {
		t.Helper()
		conn, err := DialAuthorized(ctx, server.URL, role, sess.Token)
		if err != nil {
			t.Fatal(err)
		}
		conns = append(conns, conn)
		if err := Write(ctx, conn, Message{Kind: "register", Device: &dev}); err != nil {
			t.Fatal(err)
		}
		for {
			msg, err := Read(ctx, conn)
			if err != nil {
				t.Fatal(err)
			}
			if msg.Kind == "ready" {
				return conn
			}
		}
	}

	// Online device with presence + host + terminal must count once in onlineDevices and clientVersions.
	register("account/presence", macSess, Device{
		ID: macID, Name: "Alice Mac", Platform: "macos",
		AppVersion: "0.4.0", AppBuild: "121", Protocol: controlProtocol,
	})
	register("account/host", macSess, Device{
		ID: macID, Name: "Alice Mac", Platform: "macos", Accepts: true,
	})
	register("account/terminal", macSess, Device{
		ID: macID, Name: "Alice Mac", Platform: "macos", Accepts: true,
	})
	// Second online device with an older reported version.
	register("account/presence", winSess, Device{
		ID: winID, Name: "Alice PC", Platform: "windows",
		AppVersion: "0.3.4", AppBuild: "118", Protocol: controlProtocol,
	})
	// Third online device with no version reported (legacy client).
	register("account/presence", oldSess, Device{
		ID: oldID, Name: "Legacy Phone", Platform: "android",
	})
	// Fourth device reports its version, then disconnects before we query /admin.
	offConn := register("account/presence", offSess, Device{
		ID: offID, Name: "Offline Linux", Platform: "linux",
		AppVersion: "0.3.1", AppBuild: "110", Protocol: controlProtocol,
	})
	offConn.CloseNow()
	deadline := time.Now().Add(3 * time.Second)
	for {
		var devs []adminDevice
		adminRequest(t, server.URL, "GET", "/admin/api/devices", admin.Token, 200, &devs)
		offline := false
		for _, d := range devs {
			if d.ID == offID && !d.Online {
				offline = true
			}
		}
		if offline {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("offline device did not disconnect in time")
		}
		time.Sleep(15 * time.Millisecond)
	}

	var devices []adminDevice
	adminRequest(t, server.URL, "GET", "/admin/api/devices", admin.Token, 200, &devices)
	byID := map[string]adminDevice{}
	for _, d := range devices {
		byID[d.ID] = d
	}
	if d := byID[macID]; !d.Online || d.AppVersion != "0.4.0" || d.AppBuild != "121" || d.Protocol != controlProtocol {
		t.Fatalf("mac device %+v", d)
	}
	if d := byID[winID]; !d.Online || d.AppVersion != "0.3.4" || d.AppBuild != "118" {
		t.Fatalf("win device %+v", d)
	}
	if d := byID[oldID]; !d.Online || d.AppVersion != "" || d.AppBuild != "" {
		t.Fatalf("legacy device %+v", d)
	}
	if d := byID[offID]; d.Online || d.AppVersion != "0.3.1" || d.AppBuild != "110" {
		t.Fatalf("offline device %+v", d)
	}

	var overview struct {
		OnlineUsers    int                  `json:"onlineUsers"`
		OnlineDevices  int                  `json:"onlineDevices"`
		ServerVersion  string               `json:"serverVersion"`
		ClientVersions []clientVersionCount `json:"clientVersions"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, &overview)
	if overview.OnlineUsers != 1 || overview.OnlineDevices != 3 || overview.ServerVersion != "0.4.0" {
		t.Fatalf("overview %+v", overview)
	}
	wantVersions := []clientVersionCount{
		{Version: "0.4.0", Count: 1},
		{Version: "0.3.4", Count: 1},
		{Version: "", Count: 1},
	}
	if len(overview.ClientVersions) != len(wantVersions) {
		t.Fatalf("clientVersions %+v, want %+v", overview.ClientVersions, wantVersions)
	}
	for i, want := range wantVersions {
		if overview.ClientVersions[i] != want {
			t.Fatalf("clientVersions[%d] = %+v, want %+v", i, overview.ClientVersions[i], want)
		}
	}

	var config struct {
		ServerVersion     string `json:"serverVersion"`
		MinimumController string `json:"minimumController"`
		MinimumHost       string `json:"minimumHost"`
		ForceHostUpdate   bool   `json:"forceHostUpdate"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/config", admin.Token, 200, &config)
	if config.ServerVersion != "0.4.0" || config.MinimumController != "0.3.0" || config.MinimumHost != "0.3.1" || !config.ForceHostUpdate {
		t.Fatalf("config %+v", config)
	}
}

func TestAdminSessionVersionsAndLog(t *testing.T) {
	store := accountsForTest(t)
	handler, b := newServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
		MaxSession:  time.Minute,
	})
	var logBuf bytes.Buffer
	b.diagnostics = slog.New(slog.NewJSONHandler(&logBuf, nil))

	var handlers sync.WaitGroup
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlers.Add(1)
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	}))
	var conns []*websocket.Conn
	defer func() {
		for _, c := range conns {
			c.CloseNow()
		}
		server.Close()
		handlers.Wait()
	}()

	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	hostID := strings.Repeat("1", 32)
	viewerID := strings.Repeat("2", 32)
	hostSess := seedAccountSession(t, store, server.URL, Credentials{
		User: "bob@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: hostID, Name: "Bob Host", Platform: "windows"},
	})
	var viewerSess AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{
		User: "bob@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: viewerID, Name: "Bob Mac", Platform: "macos"},
	}, 200, &viewerSess)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	readUntil := func(conn *websocket.Conn, kind string) Message {
		t.Helper()
		for {
			msg, err := Read(ctx, conn)
			if err != nil {
				t.Fatal(err)
			}
			if msg.Kind == kind {
				return msg
			}
		}
	}
	register := func(role string, sess AccountSession, dev Device) *websocket.Conn {
		t.Helper()
		conn, err := DialAuthorized(ctx, server.URL, role, sess.Token)
		if err != nil {
			t.Fatal(err)
		}
		conns = append(conns, conn)
		if err := Write(ctx, conn, Message{Kind: "register", Device: &dev}); err != nil {
			t.Fatal(err)
		}
		readUntil(conn, "ready")
		return conn
	}

	register("account/presence", hostSess, Device{
		ID: hostID, Name: "Bob Host", Platform: "windows",
		AppVersion: "0.3.4", AppBuild: "118", Protocol: controlProtocol,
	})
	host := register("account/host", hostSess, Device{
		ID: hostID, Name: "Bob Host", Platform: "windows", Accepts: true,
	})
	register("account/presence", viewerSess, Device{
		ID: viewerID, Name: "Bob Mac", Platform: "macos",
		AppVersion: "0.4.0", AppBuild: "121", Protocol: controlProtocol,
	})

	viewer, err := DialAuthorized(ctx, server.URL, "controller", viewerSess.Token)
	if err != nil {
		t.Fatal(err)
	}
	conns = append(conns, viewer)
	steps := []func() error{
		func() error {
			return Write(ctx, viewer, Message{Kind: "join", Target: hostID, Source: viewerID, Mode: ModeControl})
		},
		func() error { readUntil(host, "request"); return nil },
		func() error { readUntil(viewer, "waiting"); return nil },
		func() error { return Write(ctx, host, Message{Kind: "approval", Mode: ModeControl}) },
		func() error { readUntil(host, "accepted"); return nil },
		func() error { readUntil(viewer, "accepted"); return nil },
		func() error { return Write(ctx, host, Message{Kind: "offer", SDP: "v=0 offer"}) },
		func() error { readUntil(viewer, "offer"); return nil },
		func() error { return Write(ctx, viewer, Message{Kind: "answer", SDP: "v=0 answer"}) },
		func() error { readUntil(host, "answer"); return nil },
	}
	for i, step := range steps {
		if err := step(); err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
	}

	var sessions []activeSession
	deadline := time.Now().Add(3 * time.Second)
	for len(sessions) == 0 && time.Now().Before(deadline) {
		adminRequest(t, server.URL, "GET", "/admin/api/sessions", admin.Token, 200, &sessions)
		if len(sessions) == 0 {
			time.Sleep(20 * time.Millisecond)
		}
	}
	if len(sessions) != 1 {
		t.Fatalf("expected 1 session, got %+v", sessions)
	}
	s := sessions[0]
	if s.HostVersion != "0.3.4" || s.HostBuild != "118" || s.ViewerVersion != "0.4.0" || s.ViewerBuild != "121" {
		t.Fatalf("session versions mismatch: %+v", s)
	}

	adminRequest(t, server.URL, "DELETE", "/admin/api/sessions/"+s.ID, admin.Token, 204, nil)
	readUntil(viewer, "end")

	deadline = time.Now().Add(3 * time.Second)
	for !bytes.Contains(logBuf.Bytes(), []byte(`"ev":"session_end"`)) && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	var logged map[string]any
	for _, line := range bytes.Split(bytes.TrimSpace(logBuf.Bytes()), []byte("\n")) {
		var row map[string]any
		if json.Unmarshal(line, &row) == nil && row["ev"] == "session_end" {
			logged = row
			break
		}
	}
	if logged == nil || logged["hostVersion"] != "0.3.4 (118)" || logged["viewerVersion"] != "0.4.0 (121)" {
		t.Fatalf("session_end log missing versions: %s", logBuf.String())
	}
	if bytes.Contains(logBuf.Bytes(), []byte("bob@example.com")) {
		t.Fatalf("session_end log leaked email: %s", logBuf.String())
	}
}

func TestTrackSessionVersionSafetyAndFallbacks(t *testing.T) {
	// Standalone pairing-code mode (Accounts == nil) must not panic and omits version fields.
	var standaloneBuf bytes.Buffer
	standalone := broker{sessions: map[string]*activeSession{}}
	standalone.diagnostics = slog.New(slog.NewJSONHandler(&standaloneBuf, nil))
	standalone.trackSession(joinRequest{}, ModeControl, func() {})("normal_close", 0)
	var row map[string]any
	if json.Unmarshal(standaloneBuf.Bytes(), &row) != nil {
		t.Fatalf("invalid log JSON: %s", standaloneBuf.String())
	}
	if _, hasHost := row["hostVersion"]; hasHost {
		t.Fatalf("unexpected hostVersion in code session: %+v", row)
	}
	if _, hasViewer := row["viewerVersion"]; hasViewer {
		t.Fatalf("unexpected viewerVersion in code session: %+v", row)
	}

	// Unbound/Web session spoofing another device ID in request.source must not inherit that device's version.
	store := accountsForTest(t)
	devID := strings.Repeat("e", 32)
	_, err := store.saveDevice("carol@example.com", Device{
		ID: devID, Name: "Carol Mac", Platform: "macos",
		AppVersion: "0.4.0", AppBuild: "121", Protocol: controlProtocol,
	}, true)
	if err != nil {
		t.Fatal(err)
	}
	b := broker{config: ServerConfig{Accounts: store}, sessions: map[string]*activeSession{}}
	finish := b.trackSession(joinRequest{
		account:        true,
		hostUser:       "carol@example.com",
		hostDeviceID:   devID,
		source:         devID, // claimed by an unbound viewer session
		viewerIdentity: identity{User: "carol@example.com", Device: ""},
	}, ModeControl, func() {})
	defer finish("normal_close", 0)

	w := httptest.NewRecorder()
	b.adminSessions(w, httptest.NewRequest("GET", "/", nil), identity{})
	var items []activeSession
	if json.Unmarshal(w.Body.Bytes(), &items) != nil || len(items) != 1 {
		t.Fatalf("sessions: %s", w.Body.String())
	}
	if items[0].HostVersion != "0.4.0" || items[0].HostBuild != "121" {
		t.Fatalf("expected stored host version fallback, got %+v", items[0])
	}
	if items[0].ViewerVersion != "" || items[0].ViewerBuild != "" {
		t.Fatalf("unbound viewer inherited spoofed device version: %+v", items[0])
	}
}

func TestAdminAccountsAndDevicesPaginationAndFiltering(t *testing.T) {
	store := accountsForTest(t)
	handler, b := newServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
	})
	var handlers sync.WaitGroup
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handlers.Add(1)
		defer handlers.Done()
		handler.ServeHTTP(w, r)
	}))
	var conns []*websocket.Conn
	defer func() {
		for _, c := range conns {
			c.CloseNow()
		}
		server.Close()
		handlers.Wait()
	}()

	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	devA := strings.Repeat("a", 32)
	devB := strings.Repeat("b", 32)
	devC := strings.Repeat("c", 32)
	devD := strings.Repeat("d", 32)

	u1 := seedAccountSession(t, store, server.URL, Credentials{
		User: "alpha@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: devA, Name: "Alpha Mac", Platform: "macos"},
	})
	var u1Win AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{
		User: "alpha@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: devB, Name: "Alpha PC", Platform: "windows"},
	}, 200, &u1Win)
	u2 := seedAccountSession(t, store, server.URL, Credentials{
		User: "beta@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: devC, Name: "Beta Phone", Platform: "android"},
	})
	_ = seedAccountSession(t, store, server.URL, Credentials{
		User: "gamma@example.com", Password: "user pass 1",
		Device: &LoginDevice{ID: devD, Name: "Gamma Linux", Platform: "linux"},
	})
	if err := store.setDisabled("gamma@example.com", true); err != nil {
		t.Fatal(err)
	}
	if _, err := store.saveDevice("gamma@example.com", Device{
		ID: devD, Name: "Gamma Linux", Platform: "linux",
		AppVersion: "0.3.4", AppBuild: "118", LastSeen: 1000,
	}, true); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	register := func(sess AccountSession, dev Device) {
		t.Helper()
		conn, err := DialAuthorized(ctx, server.URL, "account/presence", sess.Token)
		if err != nil {
			t.Fatal(err)
		}
		conns = append(conns, conn)
		if err := Write(ctx, conn, Message{Kind: "register", Device: &dev}); err != nil {
			t.Fatal(err)
		}
		for {
			msg, err := Read(ctx, conn)
			if err != nil {
				t.Fatal(err)
			}
			if msg.Kind == "ready" {
				return
			}
		}
	}
	checkOnline := func(users, devices int) {
		t.Helper()
		var overview struct {
			OnlineUsers   int `json:"onlineUsers"`
			OnlineDevices int `json:"onlineDevices"`
		}
		overview.OnlineUsers = -1 // A missing field must not pass as zero.
		adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, &overview)
		if overview.OnlineUsers != users || overview.OnlineDevices != devices {
			t.Fatalf("overview %+v, want %d users and %d devices", overview, users, devices)
		}
	}
	checkOnline(0, 0)
	register(u1, Device{ID: devA, Name: "Alpha Mac", Platform: "macos", AppVersion: "0.10.0", AppBuild: "1", Protocol: controlProtocol})
	register(u1Win, Device{ID: devB, Name: "Alpha PC", Platform: "windows", AppVersion: "0.4.0", AppBuild: "121", Protocol: controlProtocol})
	checkOnline(1, 2)
	register(u2, Device{ID: devC, Name: "Beta Phone", Platform: "android"})
	checkOnline(2, 3)

	store.recordSource("alpha@example.com", devA, "192.0.2.11")
	store.recordSource("alpha@example.com", devB, "192.0.2.2")
	store.recordSource("beta@example.com", devC, "2001:db8::2")
	_ = os.Remove(store.sourcePath("gamma@example.com", devD))
	b.invalidateAdminCache()

	// Accounts pagination + sort.
	var accPage struct {
		Accounts []adminAccount `json:"accounts"`
		Total    int            `json:"total"`
		Offset   int            `json:"offset"`
		Limit    int            `json:"limit"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/accounts?offset=0&limit=2&sort=email&order=asc", admin.Token, 200, &accPage)
	if accPage.Total != 4 || len(accPage.Accounts) != 2 || accPage.Accounts[0].Email != "admin@example.com" || accPage.Accounts[1].Email != "alpha@example.com" {
		t.Fatalf("accounts page 1: %+v", accPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/accounts?offset=2&limit=2&sort=email&order=asc", admin.Token, 200, &accPage)
	if accPage.Total != 4 || len(accPage.Accounts) != 2 || accPage.Accounts[0].Email != "beta@example.com" || accPage.Accounts[1].Email != "gamma@example.com" {
		t.Fatalf("accounts page 2: %+v", accPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/accounts?status=disabled&limit=50", admin.Token, 200, &accPage)
	if accPage.Total != 1 || len(accPage.Accounts) != 1 || accPage.Accounts[0].Email != "gamma@example.com" {
		t.Fatalf("disabled accounts: %+v", accPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/accounts?status=online&q=alpha&limit=50", admin.Token, 200, &accPage)
	if accPage.Total != 1 || accPage.Accounts[0].Online != 2 {
		t.Fatalf("online alpha account: %+v", accPage)
	}

	// Devices pagination + semantic version sort + lazy source hydration.
	var devPage struct {
		Devices []adminDevice `json:"devices"`
		Total   int           `json:"total"`
		Offset  int           `json:"offset"`
		Limit   int           `json:"limit"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?offset=0&limit=2&sort=appVersion&order=desc", admin.Token, 200, &devPage)
	if devPage.Total != 4 || len(devPage.Devices) != 2 ||
		devPage.Devices[0].ID != devA || devPage.Devices[0].ConnectionIP != "192.0.2.11" ||
		devPage.Devices[1].ID != devB || devPage.Devices[1].ConnectionIP != "192.0.2.2" {
		t.Fatalf("devices version desc page 1: %+v", devPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?offset=2&limit=2&sort=appVersion&order=desc", admin.Token, 200, &devPage)
	if len(devPage.Devices) != 2 || devPage.Devices[0].ID != devD || devPage.Devices[1].ID != devC {
		t.Fatalf("devices version desc page 2 (unknown must be last): %+v", devPage)
	}

	// Online fast path + version filter + unknown filter + IP filter + IP sort.
	adminRequest(t, server.URL, "GET", "/admin/api/devices?status=online&version=0.4.0&limit=50", admin.Token, 200, &devPage)
	if devPage.Total != 1 || devPage.Devices[0].ID != devB || !devPage.Devices[0].Online {
		t.Fatalf("online version filter: %+v", devPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?status=online&version=unknown&limit=50", admin.Token, 200, &devPage)
	if devPage.Total != 1 || devPage.Devices[0].ID != devC {
		t.Fatalf("online unknown version filter: %+v", devPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?status=offline&platform=linux&limit=50", admin.Token, 200, &devPage)
	if devPage.Total != 1 || devPage.Devices[0].ID != devD || devPage.Devices[0].Online {
		t.Fatalf("offline linux filter: %+v", devPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?q=2001:db8::2&limit=50", admin.Token, 200, &devPage)
	if devPage.Total != 1 || devPage.Devices[0].ID != devC {
		t.Fatalf("device IP filter: %+v", devPage)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/devices?sort=connectionIp&order=asc&limit=50", admin.Token, 200, &devPage)
	if len(devPage.Devices) != 4 || devPage.Devices[0].ID != devB || devPage.Devices[1].ID != devA || devPage.Devices[2].ID != devC || devPage.Devices[3].ID != devD {
		t.Fatalf("device IP sort: %+v", devPage.Devices)
	}

	// Invalid parameters return 400.
	for _, bad := range []string{
		"/admin/api/accounts?sort=bogus&order=asc",
		"/admin/api/accounts?sort=email",
		"/admin/api/accounts?status=bogus",
		"/admin/api/devices?sort=bogus&order=desc",
		"/admin/api/devices?status=bogus",
		"/admin/api/devices?platform=bogus",
	} {
		adminRequest(t, server.URL, "GET", bad, admin.Token, 400, nil)
	}
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/beta@example.com/logout", admin.Token, 204, nil)
	checkOnline(1, 2)
}
