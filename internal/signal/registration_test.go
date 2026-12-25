// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"image/png"
	"net"
	"net/http"
	"net/http/httptest"
	"net/mail"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestCaptchaCreateVerifySingleUseAndExpiry(t *testing.T) {
	store := newCaptchaStore()
	now := time.Now()
	ch, code, err := store.create(now)
	if err != nil {
		t.Fatal(err)
	}
	if !captchaIDRule.MatchString(ch.ID) || len(code) != captchaLength {
		t.Fatalf("unexpected captcha: id=%q code=%q", ch.ID, code)
	}
	raw, err := base64.StdEncoding.DecodeString(ch.Image)
	if err != nil {
		t.Fatalf("captcha image not base64: %v", err)
	}
	img, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("captcha image not valid png: %v", err)
	}
	if img.Bounds().Dx() != captchaWidth || img.Bounds().Dy() != captchaHeight {
		t.Fatalf("unexpected captcha size %v", img.Bounds())
	}

	// Case-insensitive match with surrounding whitespace succeeds once, then is consumed.
	if !store.verify(ch.ID, " "+strings.ToLower(code)+" ", now.Add(time.Second)) {
		t.Fatal("valid captcha rejected")
	}
	if store.verify(ch.ID, code, now.Add(2*time.Second)) {
		t.Fatal("captcha was reusable after success")
	}

	// A wrong answer also consumes the captcha so it cannot be brute-forced.
	ch2, code2, err := store.create(now)
	if err != nil {
		t.Fatal(err)
	}
	if store.verify(ch2.ID, "0000", now.Add(time.Second)) {
		t.Fatal("wrong captcha accepted")
	}
	if store.verify(ch2.ID, code2, now.Add(2*time.Second)) {
		t.Fatal("captcha remained valid after wrong attempt")
	}

	// Expired captcha is rejected.
	ch3, code3, err := store.create(now)
	if err != nil {
		t.Fatal(err)
	}
	if store.verify(ch3.ID, code3, now.Add(captchaTTL+time.Second)) {
		t.Fatal("expired captcha accepted")
	}
}

func TestEmailCodeCooldownLockoutAndRecovery(t *testing.T) {
	store := newEmailCodeStore()
	now := time.Now()
	email := "alice@example.com"

	// Failed send releases cooldown so user can retry immediately.
	code, err := store.beginSend(email, now)
	if err != nil || !emailCodeRule.MatchString(code) {
		t.Fatalf("beginSend: %q %v", code, err)
	}
	if _, err := store.finishSend(email, "", now, false); err != nil {
		t.Fatal(err)
	}

	code, err = store.beginSend(email, now.Add(time.Second))
	if err != nil {
		t.Fatalf("retry after failed send blocked: %v", err)
	}
	if _, err := store.finishSend(email, code, now.Add(time.Second), true); err != nil {
		t.Fatal(err)
	}

	// Cooldown blocks immediate resend.
	if _, err := store.beginSend(email, now.Add(30*time.Second)); !errors.Is(err, errEmailCodeRate) {
		t.Fatalf("cooldown did not block: %v", err)
	}

	// 5 wrong guesses invalidate the code.
	for i := 0; i < emailCodeMaxAttempts; i++ {
		wrong := "000000"
		if code == wrong {
			wrong = "111111"
		}
		if store.verifyAndConsume(email, wrong, now.Add(2*time.Second)) {
			t.Fatal("wrong email code accepted")
		}
	}
	if store.verifyAndConsume(email, code, now.Add(2*time.Second)) {
		t.Fatal("email code still valid after max attempts")
	}

	// After cooldown, a new code works once.
	nextTime := now.Add(emailCodeCooldown + 2*time.Second)
	code2, err := store.beginSend(email, nextTime)
	if err != nil {
		t.Fatalf("resend after cooldown failed: %v", err)
	}
	if _, err := store.finishSend(email, code2, nextTime, true); err != nil {
		t.Fatal(err)
	}
	if !store.verifyAndConsume(email, code2, nextTime.Add(time.Second)) {
		t.Fatal("valid email code rejected")
	}
	if store.verifyAndConsume(email, code2, nextTime.Add(2*time.Second)) {
		t.Fatal("email code was reusable")
	}
}

func TestEmailRegistrationFlowHTTP(t *testing.T) {
	store := accountsForTest(t)
	var mu sync.Mutex
	sent := map[string]string{}
	var failSend bool
	mailer := MailSenderFunc(func(_ context.Context, to, code string, ttl time.Duration) error {
		mu.Lock()
		defer mu.Unlock()
		if failSend {
			return errors.New("smtp down")
		}
		sent[to] = code
		return nil
	})

	handler := NewServer(ServerConfig{Accounts: store, Mailer: mailer})
	// Intercept captcha creation helper using a direct broker instance so we can
	// exercise both the HTTP captcha endpoint and obtain valid captcha answers.
	server := httptest.NewServer(handler)
	defer server.Close()

	// HTTP captcha endpoint returns 201 and valid base64 PNG.
	var ch captchaChallenge
	accountRequest(t, server.URL, "POST", "/api/accounts/captcha", "", nil, 201, &ch)
	if !captchaIDRule.MatchString(ch.ID) || ch.Expires <= time.Now().Unix() {
		t.Fatalf("invalid captcha response: %+v", ch)
	}
	raw, err := base64.StdEncoding.DecodeString(ch.Image)
	if err != nil {
		t.Fatalf("decode captcha image: %v", err)
	}
	if _, err := png.Decode(bytes.NewReader(raw)); err != nil {
		t.Fatalf("invalid captcha png: %v", err)
	}

	// Build a second server with accessible broker to test the complete verified flow.
	b := &broker{
		config:         ServerConfig{Accounts: store, Mailer: mailer},
		rooms:          make(map[string]*room),
		attempts:       make(map[string]map[string]int),
		connections:    make(chan struct{}, 16),
		devices:        make(map[string]*liveDevice),
		watchers:       make(map[*watcher]struct{}),
		passwordChecks: make(chan struct{}, 4),
		qrRequests:     make(map[string]*qrRequest),
		captchas:       newCaptchaStore(),
		emailCodes:     newEmailCodeStore(),
	}
	mux := httptest.NewServer(httpHandlerForBrokerTest(b))
	defer mux.Close()

	issueCaptcha := func() (string, string) {
		t.Helper()
		c, code, err := b.captchas.create(time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return c.ID, code
	}

	// Invalid email rejected before sending.
	cid, ccode := issueCaptcha()
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "not-an-email", "captchaId": cid, "captchaCode": ccode,
	}, 400, nil)

	// Wrong captcha rejected and consumed.
	cid, ccode = issueCaptcha()
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "Alice@Example.com", "captchaId": cid, "captchaCode": "0000",
	}, 400, nil)
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "Alice@Example.com", "captchaId": cid, "captchaCode": ccode,
	}, 400, nil)

	// Mailer failure returns 503 and does not trap cooldown.
	mu.Lock()
	failSend = true
	mu.Unlock()
	cid, ccode = issueCaptcha()
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "Alice@Example.com", "captchaId": cid, "captchaCode": ccode,
	}, 503, nil)

	// Successful code send returns 200 with cooldown and delivers 6-digit code.
	mu.Lock()
	failSend = false
	mu.Unlock()
	cid, ccode = issueCaptcha()
	var ticket struct {
		Expires  int64 `json:"expires"`
		Cooldown int   `json:"cooldown"`
	}
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": " Alice@Example.com ", "captchaId": cid, "captchaCode": strings.ToLower(ccode),
	}, 200, &ticket)
	if ticket.Cooldown != 60 || ticket.Expires <= time.Now().Unix() {
		t.Fatalf("unexpected code ticket: %+v", ticket)
	}
	mu.Lock()
	emailCode := sent["alice@example.com"]
	mu.Unlock()
	if !emailCodeRule.MatchString(emailCode) {
		t.Fatalf("missing delivered email code: %q", emailCode)
	}

	// Immediate resend hits cooldown (429).
	cid, ccode = issueCaptcha()
	accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "alice@example.com", "captchaId": cid, "captchaCode": ccode,
	}, 429, nil)

	// Registration without/with wrong email code fails (400).
	accountRequest(t, mux.URL, "POST", "/api/accounts/register", "", Credentials{
		User: "alice@example.com", Password: "secret-password",
	}, 400, nil)
	wrongCode := "000000"
	if emailCode == wrongCode {
		wrongCode = "999999"
	}
	accountRequest(t, mux.URL, "POST", "/api/accounts/register", "", Credentials{
		User: "alice@example.com", Password: "secret-password", Code: wrongCode,
	}, 400, nil)

	// Registration with valid email code succeeds (201) and signs in.
	var session AccountSession
	accountRequest(t, mux.URL, "POST", "/api/accounts/register", "", Credentials{
		User: " Alice@Example.com ", Password: "secret-password", Code: emailCode,
	}, 201, &session)
	rec, readErr := store.readRecord(session.User)
	if readErr != nil || rec.RegistrationIP != "127.0.0.1" || rec.LastLoginIP != rec.RegistrationIP {
		t.Fatal("registration metadata", readErr)
	}
	if events, _, err := store.readAudit(AuditQuery{Type: "register", Limit: 1}); err != nil || len(events) != 1 || events[0].IP != rec.RegistrationIP {
		t.Fatal("registration audit", err)
	}
	if session.User != "alice@example.com" || !tokenRule.MatchString(session.Token) {
		t.Fatalf("unexpected session: %+v", session)
	}

	// An existing address answers exactly like a new one. Its owner is told by
	// mail, and no code exists that could complete the sign-up.
	accountRequest(t, mux.URL, "POST", "/api/accounts/register", "", Credentials{
		User: "alice@example.com", Password: "secret-password", Code: emailCode,
	}, 400, nil)
	answers := map[string]map[string]any{}
	for _, email := range []string{"alice@example.com", "new@example.com"} {
		b.emailCodes = newEmailCodeStore()
		for _, want := range []int{200, 429} {
			cid, ccode = issueCaptcha()
			var answer map[string]any
			accountRequest(t, mux.URL, "POST", "/api/accounts/register/code", "", map[string]string{
				"email": email, "captchaId": cid, "captchaCode": ccode,
			}, want, &answer)
			if want == 200 {
				delete(answer, "expires")
				answers[email] = answer
			}
		}
		accountRequest(t, mux.URL, "POST", "/api/accounts/register", "", Credentials{
			User: email, Password: "secret-password", Code: "000000",
		}, 400, nil)
	}
	if !reflect.DeepEqual(answers["alice@example.com"], answers["new@example.com"]) {
		t.Fatalf("answers differ: %v", answers)
	}
	mu.Lock()
	notice, code := sent["alice@example.com"], sent["new@example.com"]
	mu.Unlock()
	if notice != "" || code == "" {
		t.Fatalf("existing address got code %q; new one got %q", notice, code)
	}

	// Login works with email + password, and rejects unexpected code field.
	accountRequest(t, mux.URL, "POST", "/api/accounts/login", "", Credentials{
		User: "alice@example.com", Password: "secret-password", Code: "123456",
	}, 400, nil)
	var loggedIn AccountSession
	accountRequest(t, mux.URL, "POST", "/api/accounts/login", "", Credentials{
		User: "ALICE@example.com", Password: "secret-password",
	}, 200, &loggedIn)
	if loggedIn.User != "alice@example.com" {
		t.Fatalf("unexpected login user: %q", loggedIn.User)
	}
}

func TestRegistrationDisabledWithoutMailer(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store}))
	defer server.Close()
	accountRequest(t, server.URL, "POST", "/api/accounts/register/code", "", map[string]string{
		"email": "alice@example.com", "captchaId": strings.Repeat("a", 32), "captchaCode": "ABCD",
	}, 503, nil)
	accountRequest(t, server.URL, "POST", "/api/accounts/register", "", Credentials{
		User: "alice@example.com", Password: "secret-password", Code: "123456",
	}, 503, nil)
}

func TestSMTPMailerDeliversVerificationCode(t *testing.T) {
	testSMTPDelivery(t, (*SMTPMailer).SendVerificationCode, "注册 Open Remote 账号")
}

func TestSMTPMailerDeliversInvitation(t *testing.T) {
	testSMTPDelivery(t, (*SMTPMailer).SendInvitation, "选择「注册」", "无需再点", "10 分钟内有效")
}

func testSMTPDelivery(t *testing.T, send func(*SMTPMailer, context.Context, string, string, time.Duration) error, expected ...string) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	var (
		mu       sync.Mutex
		gotFrom  string
		gotTo    string
		gotData  string
		gotAuth  bool
		srvError error
	)
	done := make(chan struct{})
	go func() {
		defer close(done)
		conn, err := ln.Accept()
		if err != nil {
			mu.Lock()
			srvError = err
			mu.Unlock()
			return
		}
		defer conn.Close()
		r := bufio.NewReader(conn)
		write := func(line string) { _, _ = fmt.Fprintf(conn, "%s\r\n", line) }
		write("220 127.0.0.1 ESMTP ready")
		inData := false
		var dataBuf strings.Builder
		for {
			line, err := r.ReadString('\n')
			if err != nil {
				return
			}
			line = strings.TrimRight(line, "\r\n")
			if inData {
				if line == "." {
					inData = false
					mu.Lock()
					gotData = dataBuf.String()
					mu.Unlock()
					write("250 2.0.0 Ok")
					continue
				}
				dataBuf.WriteString(line)
				dataBuf.WriteString("\r\n")
				continue
			}
			upper := strings.ToUpper(line)
			switch {
			case strings.HasPrefix(upper, "EHLO"):
				write("250-127.0.0.1")
				write("250 AUTH PLAIN")
			case strings.HasPrefix(upper, "AUTH PLAIN"):
				mu.Lock()
				gotAuth = true
				mu.Unlock()
				write("235 2.7.0 Authentication successful")
			case strings.HasPrefix(upper, "MAIL FROM:"):
				mu.Lock()
				gotFrom = line
				mu.Unlock()
				write("250 Ok")
			case strings.HasPrefix(upper, "RCPT TO:"):
				mu.Lock()
				gotTo = line
				mu.Unlock()
				write("250 Ok")
			case upper == "DATA":
				inData = true
				write("354 End data with <CR><LF>.<CR><LF>")
			case upper == "QUIT":
				write("221 Bye")
				return
			default:
				write("502 Unrecognized command")
			}
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	_, _ = fmt.Sscanf(portStr, "%d", &port)
	mailer, err := NewSMTPMailer(SMTPConfig{
		Host:     host,
		Port:     port,
		Username: "noreply@example.com",
		Password: "app-password",
		From:     "Open Remote <noreply@example.com>",
		TLSMode:  "none",
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := send(mailer, context.Background(), "alice@example.com", "849201", 10*time.Minute); err != nil {
		t.Fatalf("send: %v", err)
	}
	<-done
	mu.Lock()
	defer mu.Unlock()
	if srvError != nil {
		t.Fatal(srvError)
	}
	if !gotAuth || !strings.Contains(gotFrom, "noreply@example.com") || !strings.Contains(gotTo, "alice@example.com") {
		t.Fatalf("unexpected smtp envelope: auth=%v from=%q to=%q", gotAuth, gotFrom, gotTo)
	}
	msg, err := mail.ReadMessage(strings.NewReader(gotData))
	if err != nil {
		t.Fatalf("read mail: %v", err)
	}
	from, err := mail.ParseAddress(msg.Header.Get("From"))
	if err != nil || from.Name != "Open Remote" || from.Address != "noreply@example.com" {
		t.Fatalf("unexpected From header: %q (%v)", msg.Header.Get("From"), err)
	}
	// Extract base64 body after blank line and check that the 6-digit code is present.
	_, bodyPart, ok := strings.Cut(gotData, "\r\n\r\n")
	if !ok {
		t.Fatalf("missing MIME body separator in %q", gotData)
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(bodyPart, "\r\n", ""))
	if err != nil {
		t.Fatalf("decode mail body: %v", err)
	}
	for _, part := range append(expected, "849201") {
		if !strings.Contains(string(decoded), part) {
			t.Fatalf("verification email missing %q", part)
		}
	}
}

func httpHandlerForBrokerTest(b *broker) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/accounts/captcha", b.createCaptcha)
	mux.HandleFunc("POST /api/accounts/register/code", b.sendRegisterCode)
	mux.HandleFunc("POST /api/accounts/register", b.accountCredentials)
	mux.HandleFunc("POST /api/accounts/login", b.accountCredentials)
	return mux
}
