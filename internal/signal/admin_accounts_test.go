// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"errors"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func adminAccountsServer(t *testing.T, mailer MailSender) (*broker, string, AccountSession) {
	t.Helper()
	store := accountsForTest(t)
	const owner = "owner@example.com"
	h, b := newServer(ServerConfig{Accounts: store, Mailer: mailer, AdminEmails: []string{owner, "admin@example.com"}})
	server := httptest.NewServer(h)
	t.Cleanup(server.Close)
	admin := seedAccountSession(t, store, server.URL, Credentials{User: owner, Password: "owner password"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)
	return b, server.URL, admin
}

func TestAdminRegistrationPolicy(t *testing.T) {
	mail := make(chan string, 3)
	b, url, admin := adminAccountsServer(t, MailSenderFunc(func(_ context.Context, _, code string, _ time.Duration) error {
		mail <- code
		return nil
	}))
	store := b.config.Accounts
	creds := Credentials{User: "existing@example.com", Password: "user password"}
	user := seedAccountSession(t, store, url, creds)
	const path = "/admin/api/config/registration"
	off := map[string]bool{"enabled": false}
	accountRequest(t, url, "PUT", path, "", off, 401, nil)
	accountRequest(t, url, "PUT", path, user.Token, off, 403, nil)
	accountRequest(t, url, "PUT", path, admin.Token, map[string]any{}, 400, nil)
	check := func(enabled bool) {
		t.Helper()
		var config map[string]any
		adminRequest(t, url, "GET", "/admin/api/config", admin.Token, 200, &config)
		reopened, err := OpenAccounts(store.directory)
		if err != nil || config["registrationEnabled"] != enabled || reopened.registrationAllowed() != enabled {
			t.Fatalf("registration should be %t before and after restart: %v", enabled, err)
		}
	}
	codeRequest := func(email string) map[string]string {
		t.Helper()
		challenge, answer, err := b.captchas.create(time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return map[string]string{"email": email, "captchaId": challenge.ID, "captchaCode": answer}
	}
	check(true)
	const register = "/api/accounts/register"
	input := Credentials{User: "new@example.com", Password: "new password"}
	accountRequest(t, url, "POST", register+"/code", "", codeRequest(input.User), 200, nil)
	input.Code = receivedCode(t, mail)
	const pending = "pending@example.com"
	delayed, err := b.emailCodes.beginSend(pending, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	accountRequest(t, url, "PUT", path, admin.Token, off, 204, nil)
	check(false)
	accountRequest(t, url, "POST", register+"/code", "", codeRequest("blocked@example.com"), 403, nil)
	accountRequest(t, url, "POST", register, "", input, 403, nil)
	if len(mail) != 0 || store.Register(input) != errRegistrationClosed {
		t.Fatal("closed registration sent mail or accepted an account")
	}
	accountRequest(t, url, "POST", "/api/accounts/login", "", creds, 200, nil)
	accountRequest(t, url, "POST", "/api/accounts/password/reset/code", "", codeRequest(user.User), 200, nil)
	select {
	case <-mail:
	case <-time.After(2 * time.Second):
		t.Fatal("registration switch blocked password recovery")
	}
	accountRequest(t, url, "PUT", path, admin.Token, map[string]bool{"enabled": true}, 204, nil)
	check(true)
	// A delivery started before closing cannot issue a usable code on reopening.
	if _, err := b.emailCodes.finishSend(pending, delayed, time.Now(), true); err != nil {
		t.Fatal(err)
	}
	if b.emailCodes.verifyAndConsume(pending, delayed, time.Now()) {
		t.Fatal("stale delivery accepted")
	}
	accountRequest(t, url, "POST", register, "", input, 400, nil)
	input.User = "fresh@example.com"
	accountRequest(t, url, "POST", register+"/code", "", codeRequest(input.User), 200, nil)
	input.Code = receivedCode(t, mail)
	accountRequest(t, url, "POST", register, "", input, 201, nil)
	var log struct{ Events []AuditEvent }
	adminRequest(t, url, "GET", "/admin/api/events?type=admin_registration", admin.Token, 200, &log)
	if len(log.Events) != 2 || log.Events[0].Actor != admin.User || log.Events[1].Detail != "false" {
		t.Fatalf("unexpected audit: %+v", log.Events)
	}
}

func TestRegistrationPolicyFailedWriteAndMalformedFile(t *testing.T) {
	store := accountsForTest(t)
	if err := os.Mkdir(store.registrationPolicyPath(), 0700); err != nil {
		t.Fatal(err)
	}
	if store.setRegistrationEnabled(false) == nil || !store.registrationAllowed() {
		t.Fatal("failed write changed live policy")
	}
	if err := os.Remove(store.registrationPolicyPath()); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(store.registrationPolicyPath(), []byte("true?"), 0600); err != nil {
		t.Fatal(err)
	}
	reopened, err := OpenAccounts(store.directory)
	if err != nil || reopened.registrationAllowed() {
		t.Fatalf("corrupt policy should not allow public registration: %v", err)
	}
}

func testInvitationServer(t *testing.T) (*broker, string, AccountSession, <-chan string) {
	t.Helper()
	mail := make(chan string, 4)
	b, url, admin := adminAccountsServer(t, MailSenderFunc(func(_ context.Context, _, code string, _ time.Duration) error {
		mail <- code
		return nil
	}))
	return b, url, admin, mail
}

func receivedCode(t *testing.T, mail <-chan string) string {
	t.Helper()
	select {
	case code := <-mail:
		if !emailCodeRule.MatchString(code) {
			t.Fatal("invalid email code")
		}
		return code
	case <-time.After(2 * time.Second):
		t.Fatal("expected verification email")
		return ""
	}
}

func TestAdminProvisionWithoutPublicRegistration(t *testing.T) {
	b, url, admin, mail := testInvitationServer(t)
	store := b.config.Accounts
	const path = "/admin/api/accounts"
	const email = "test+pc@example.com"
	user := seedAccountSession(t, store, url, Credentials{User: "other@example.com", Password: "other password"})
	input := map[string]string{"email": " Test+PC@Example.com "}
	accountRequest(t, url, "PUT", "/admin/api/config/registration", admin.Token, map[string]bool{"enabled": false}, 204, nil)
	for _, op := range []struct{ method, path string }{{"POST", path}, {"DELETE", path + "/" + user.User}} {
		accountRequest(t, url, op.method, op.path, "", input, 401, nil)
		accountRequest(t, url, op.method, op.path, user.Token, input, 403, nil)
	}
	for _, bad := range []map[string]string{{"email": "invalid"}, {"email": email, "password": "short"}, {"email": email, "password": "password", "role": "admin"}} {
		accountRequest(t, url, "POST", path, admin.Token, bad, 400, nil)
	}
	accountRequest(t, url, "POST", path, admin.Token, map[string]string{"email": "ADMIN@example.com"}, 409, nil)
	adminRequest(t, url, "DELETE", path+"/"+admin.User, admin.Token, 409, nil)
	adminRequest(t, url, "DELETE", path+"/admin@example.com", admin.Token, 409, nil)
	var result map[string]any
	accountRequest(t, url, "POST", path, admin.Token, input, 201, &result)
	record, err := store.readRecord(email)
	if err != nil || len(result) != 1 || result["email"] != email || !record.Invited || record.CreatedAt == 0 || record.LastLogin != 0 || record.LastLoginIP != "" || record.RegistrationIP != "" {
		t.Fatalf("unexpected provision response or login metadata: %v", err)
	}
	accountRequest(t, url, "POST", path, admin.Token, input, 409, nil)
	code := receivedCode(t, mail)
	adminRequest(t, url, "POST", path+"/"+email+"/resend-invitation", admin.Token, 429, nil)
	accountRequest(t, url, "POST", "/api/accounts/login", "", Credentials{User: email, Password: "new password"}, 401, nil)
	accountRequest(t, url, "POST", "/api/accounts/password/reset", "", map[string]string{"email": email, "code": code, "password": "new password"}, 400, nil)
	wrong := "000000"
	if wrong == code {
		wrong = "111111"
	}
	accountRequest(t, url, "POST", "/api/accounts/register", "", Credentials{User: email, Password: "new password", Code: wrong}, 403, nil)
	invite := Credentials{User: email, Password: "new password", Code: code}
	var signedIn AccountSession
	accountRequest(t, url, "POST", "/api/accounts/register", "", invite, 201, &signedIn)
	adminRequest(t, url, "DELETE", path+"/"+email+"/invitation", admin.Token, 409, nil)
	accountRequest(t, url, "POST", "/api/accounts/register", "", invite, 403, nil)
	adminRequest(t, url, "POST", path+"/"+email+"/resend-invitation", admin.Token, 409, nil)
	if record, err := store.readRecord(email); err != nil || record.Invited || record.LastLogin == 0 {
		t.Fatal("activation was not persisted")
	}
	ch, answer, err := b.captchas.create(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	accountRequest(t, url, "POST", "/api/accounts/password/reset/code", "", map[string]string{"email": email, "captchaId": ch.ID, "captchaCode": answer}, 200, nil)
	reset := receivedCode(t, mail)
	deadline := time.Now().Add(time.Second)
	for len(b.resetMailSlots) > 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	accountRequest(t, url, "POST", "/api/accounts/password/reset", "", map[string]string{"email": email, "code": reset, "password": "changed password"}, 204, nil)
	accountRequest(t, url, "GET", "/api/account", signedIn.Token, nil, 401, nil)
	accountRequest(t, url, "POST", "/api/accounts/login", "", Credentials{User: email, Password: "changed password"}, 200, nil)
	accountRequest(t, url, "GET", "/api/account", user.Token, nil, 200, nil)
	store.SetMaxAccounts(3)
	accountRequest(t, url, "POST", path, admin.Token, map[string]string{"email": "extra@example.com"}, 503, nil)
}

func TestInvitationRequiresDeliveryAndCanBeRevoked(t *testing.T) {
	const email = "invited@example.com"
	const path = "/admin/api/accounts"
	input := map[string]string{"email": email}
	for _, mailer := range []MailSender{nil, NewLogMailer(t.Logf), MailSenderFunc(func(context.Context, string, string, time.Duration) error { return errors.New("mail unavailable") })} {
		b, url, admin := adminAccountsServer(t, mailer)
		accountRequest(t, url, "POST", path, admin.Token, input, 503, nil)
		if exists, err := b.config.Accounts.exists(email); err != nil || exists {
			t.Fatal("failed invite used a slot")
		}
	}
	b, url, admin, mail := testInvitationServer(t)
	accountRequest(t, url, "POST", path, admin.Token, input, 201, nil)
	old := receivedCode(t, mail)
	// A restart keeps the reservation but not the in-memory one-time code.
	store, err := OpenAccounts(b.config.Accounts.directory)
	if err != nil {
		t.Fatal(err)
	}
	config := b.config
	config.Accounts = store
	server := httptest.NewServer(NewServer(config))
	defer server.Close()
	accountRequest(t, server.URL, "POST", "/api/accounts/register", "", Credentials{User: email, Password: "user password", Code: old}, 400, nil)
	adminRequest(t, server.URL, "POST", path+"/"+email+"/resend-invitation", admin.Token, 204, nil)
	newCode := receivedCode(t, mail)
	adminRequest(t, server.URL, "DELETE", path+"/"+email, admin.Token, 409, nil)
	adminRequest(t, server.URL, "DELETE", path+"/"+email+"/invitation", admin.Token, 204, nil)
	accountRequest(t, server.URL, "POST", "/api/accounts/register", "", Credentials{User: email, Password: "user password", Code: newCode}, 400, nil)
}

func TestInvitationRevokedDuringDelivery(t *testing.T) {
	const email = "delayed@example.com"
	var url, delivered string
	var admin AccountSession
	mailer := MailSenderFunc(func(_ context.Context, address, code string, _ time.Duration) error {
		delivered = code
		adminRequest(t, url, "DELETE", "/admin/api/accounts/"+address+"/invitation", admin.Token, 204, nil)
		return nil
	})
	b, url, admin := adminAccountsServer(t, mailer)
	reply := httptest.NewRecorder()
	b.inviteAccount(reply, httptest.NewRequest("POST", "/admin/api/accounts", nil), identity{User: admin.User}, email, false)
	if reply.Code != 409 || delivered == "" || b.inviteCodes.verifyAndConsume(email, delivered, time.Now()) {
		t.Fatal("revoked invitation completed after delivery")
	}
}

func TestAdminDeleteAccountAndReuseEmail(t *testing.T) {
	b, url, admin, mail := testInvitationServer(t)
	store := b.config.Accounts
	const path = "/admin/api/accounts"
	const email = "alice@example.com"
	device := &LoginDevice{ID: strings.Repeat("a", 32), Name: "Laptop", Platform: "macos"}
	old := seedAccountSession(t, store, url, Credentials{User: email, Password: "old password", Device: device})
	previous, ok := store.authenticate("Bearer " + old.Token)
	if !ok {
		t.Fatal("expected initial login")
	}
	other := seedAccountSession(t, store, url, Credentials{User: "bob@example.com", Password: "other password", Device: device})
	var browser AccountSession
	accountRequest(t, url, "POST", "/api/accounts/login", "", Credentials{User: email, Password: "old password"}, 200, &browser)
	var qr qrCredentials
	accountRequest(t, url, "POST", "/api/accounts/qr/start", "", qrDevice{Name: "Offline PC", Platform: "windows"}, 201, &qr)
	accountRequest(t, url, "POST", "/api/accounts/qr/approve", old.Token, qrCredentials{Code: qr.Code}, 204, nil)
	resetCode, err := b.resetCodes.beginSend(email, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := b.resetCodes.finishSend(email, resetCode, time.Now(), true); err != nil {
		t.Fatal(err)
	}
	settings, err := store.getAssistSettings(email, device.ID, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	otherSettings, err := store.getAssistSettings(other.User, device.ID, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	files := []string{store.favoritesPath(email), store.wallpaperPath(email, device.ID), store.quickLaunchPath(email, device.ID), store.quickLaunchIconPath(email, device.ID, "icon")}
	for _, file := range files {
		if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte("[]"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	files = append(files, store.userFile(email), store.deviceFolder(email), store.assistIndexPath(settings.AssistID), store.assistConfigFolder(email))
	for _, sess := range []AccountSession{old, browser} {
		files = append(files, filepath.Join(store.directory, "sessions", tokenKey(sess.Token)+".json"))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	events, err := DialAuthorized(ctx, url, "account/events", "")
	if err != nil {
		t.Fatal(err)
	}
	defer events.CloseNow()
	if err := Write(ctx, events, Message{Kind: "auth", Token: browser.Token}); err != nil {
		t.Fatal(err)
	}
	if msg, err := Read(ctx, events); err != nil || msg.Kind != "ready" {
		t.Fatalf("events: %s %v", msg.Kind, err)
	}
	host, err := DialAuthorized(ctx, url, "account/host", old.Token)
	if err != nil {
		t.Fatal(err)
	}
	defer host.CloseNow()
	if err := Write(ctx, host, Message{Kind: "register", Device: &Device{ID: device.ID, Name: device.Name, Platform: device.Platform}}); err != nil {
		t.Fatal(err)
	}
	if msg, err := Read(ctx, host); err != nil || msg.Kind != "ready" {
		t.Fatalf("host: %s %v", msg.Kind, err)
	}
	adminRequest(t, url, "DELETE", path+"/Alice%40Example.com", admin.Token, 204, nil)
	if err := readUntilClosed(ctx, host); err != nil {
		t.Fatal("host still connected", err)
	}
	if err := readUntilClosed(ctx, events); err != nil {
		t.Fatal("browser still connected", err)
	}
	adminRequest(t, url, "DELETE", path+"/"+email, admin.Token, 404, nil)
	for _, file := range files {
		if _, err := os.Stat(file); !os.IsNotExist(err) {
			t.Errorf("unexpected file after deletion: %s (%v)", file, err)
		}
	}
	accountRequest(t, url, "POST", path, admin.Token, map[string]string{"email": email}, 201, nil)
	accountRequest(t, url, "POST", "/api/accounts/register", "", Credentials{User: email, Password: "fresh password", Code: receivedCode(t, mail)}, 201, nil)
	if _, err := store.addFavorite(previous, otherSettings.AssistID, "", "", "", "", time.Now()); !errors.Is(err, errBadCredentials) {
		t.Fatal("a delayed request from the deleted account could modify the new account")
	}
	accountRequest(t, url, "GET", "/api/account", old.Token, nil, 401, nil)
	accountRequest(t, url, "GET", "/api/account", browser.Token, nil, 401, nil)
	accountRequest(t, url, "POST", "/api/accounts/qr/claim", "", qr, 410, nil)
	accountRequest(t, url, "POST", "/api/accounts/password/reset", "", map[string]string{"email": email, "code": resetCode, "password": "not applied"}, 400, nil)
	accountRequest(t, url, "POST", "/api/accounts/login", "", Credentials{User: email, Password: "old password"}, 401, nil)
	var fresh AccountSession
	accountRequest(t, url, "POST", "/api/accounts/login", "", Credentials{User: email, Password: "fresh password"}, 200, &fresh)
	var devices []Device
	accountRequest(t, url, "GET", "/api/account/devices", fresh.Token, nil, 200, &devices)
	if len(devices) != 0 {
		t.Fatal("replacement account inherited device")
	}
	accountRequest(t, url, "GET", "/api/account/devices", other.Token, nil, 200, &devices)
	if len(devices) != 1 || devices[0].AssistID != otherSettings.AssistID {
		t.Fatal("unrelated user affected")
	}
	for _, kind := range []string{"admin_delete_account", "admin_create_account"} {
		var log struct{ Events []AuditEvent }
		adminRequest(t, url, "GET", "/admin/api/events?type="+kind, admin.Token, 200, &log)
		if len(log.Events) != 1 || log.Events[0].User != email || log.Events[0].Actor != admin.User {
			t.Fatalf("audit: %+v", log.Events)
		}
	}
}

func TestAdminRetryInterruptedDeletion(t *testing.T) {
	b, url, admin, _ := testInvitationServer(t)
	store := b.config.Accounts
	const path = "/admin/api/accounts"
	const email = "pending@example.com"
	user := seedAccountSession(t, store, url, Credentials{User: email, Password: "user password"})
	// A non-empty directory in place of the favorites file makes removal fail
	// even when the tests run with elevated filesystem permissions.
	block := store.favoritesPath(email)
	if err := os.MkdirAll(filepath.Join(block, "child"), 0700); err != nil {
		t.Fatal(err)
	}
	adminRequest(t, url, "DELETE", path+"/"+email, admin.Token, 503, nil)
	accountRequest(t, url, "GET", "/api/account", user.Token, nil, 401, nil)
	reopened, err := OpenAccounts(store.directory)
	if err != nil {
		t.Fatal(err)
	}
	record, err := reopened.readRecord(email)
	if err != nil || !record.Disabled || !record.Deleting || reopened.setDisabled(email, false) == nil {
		t.Fatal("partial delete must remain disabled")
	}
	accountRequest(t, url, "POST", path, admin.Token, map[string]string{"email": email}, 409, nil)
	if err := os.RemoveAll(block); err != nil {
		t.Fatal(err)
	}
	adminRequest(t, url, "DELETE", path+"/"+email, admin.Token, 204, nil)
	accountRequest(t, url, "POST", path, admin.Token, map[string]string{"email": email}, 201, nil)
}
