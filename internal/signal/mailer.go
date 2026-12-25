// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"fmt"
	"mime"
	"net"
	"net/mail"
	"net/smtp"
	"strconv"
	"strings"
	"time"
)

// MailSender delivers account verification emails.
type MailSender interface {
	SendVerificationCode(ctx context.Context, to, code string, ttl time.Duration) error
	// SendAccountExists answers a sign-up for an address that has an account.
	// Only the mailbox owner may learn that, never whoever asked.
	SendAccountExists(ctx context.Context, to string) error
}

type passwordResetMailer interface {
	SendPasswordResetCode(ctx context.Context, to, code string, ttl time.Duration) error
}

type invitationMailer interface {
	passwordResetMailer
	SendInvitation(ctx context.Context, to, code string, ttl time.Duration) error
}

// MailSenderFunc adapts a plain function to MailSender.
type MailSenderFunc func(ctx context.Context, to, code string, ttl time.Duration) error

func (f MailSenderFunc) SendVerificationCode(ctx context.Context, to, code string, ttl time.Duration) error {
	return f(ctx, to, code, ttl)
}

func (f MailSenderFunc) SendAccountExists(ctx context.Context, to string) error {
	return f(ctx, to, "", 0)
}

func (f MailSenderFunc) SendPasswordResetCode(ctx context.Context, to, code string, ttl time.Duration) error {
	return f(ctx, to, code, ttl)
}

func (f MailSenderFunc) SendInvitation(ctx context.Context, to, code string, ttl time.Duration) error {
	return f(ctx, to, code, ttl)
}

// SMTPConfig configures outbound email delivery over standard SMTP.
type SMTPConfig struct {
	Host     string
	Port     int
	Username string
	Password string
	From     string
	// TLSMode is "auto" (default: implicit TLS on port 465, STARTTLS otherwise),
	// "smtps" (implicit TLS), "starttls" (require STARTTLS), or "none" (local dev relay).
	TLSMode string
}

type SMTPMailer struct {
	host       string
	port       int
	username   string
	password   string
	fromAddr   string
	fromHeader string
	tlsMode    string
	tlsConfig  *tls.Config
}

func NewSMTPMailer(cfg SMTPConfig) (*SMTPMailer, error) {
	host := strings.TrimSpace(cfg.Host)
	if host == "" || strings.ContainsAny(host, " \t\r\n") {
		return nil, errors.New("invalid SMTP host")
	}
	port := cfg.Port
	if port == 0 {
		port = 587
	}
	if port < 1 || port > 65535 {
		return nil, fmt.Errorf("invalid SMTP port %d", port)
	}
	rawFrom := strings.TrimSpace(cfg.From)
	if rawFrom == "" {
		rawFrom = strings.TrimSpace(cfg.Username)
	}
	if rawFrom == "" || strings.ContainsAny(rawFrom, "\r\n") {
		return nil, errors.New("invalid SMTP from address")
	}
	parsedFrom, err := mail.ParseAddress(rawFrom)
	if err != nil || !validEmail(canonicalUser(parsedFrom.Address)) {
		return nil, errors.New("invalid SMTP from address")
	}
	// An empty or generic sender label falls back to the product name.
	switch strings.ToLower(strings.Join(strings.Fields(parsedFrom.Name), "")) {
	case "", "openremote":
		parsedFrom.Name = "Open Remote"
	}
	tlsMode := strings.ToLower(strings.TrimSpace(cfg.TLSMode))
	switch tlsMode {
	case "", "auto":
		tlsMode = "auto"
	case "smtps", "starttls", "none":
	default:
		return nil, fmt.Errorf("invalid SMTP TLS mode %q", cfg.TLSMode)
	}
	return &SMTPMailer{
		host:       host,
		port:       port,
		username:   cfg.Username,
		password:   cfg.Password,
		fromAddr:   parsedFrom.Address,
		fromHeader: parsedFrom.String(),
		tlsMode:    tlsMode,
	}, nil
}

func (m *SMTPMailer) SendVerificationCode(ctx context.Context, to, code string, ttl time.Duration) error {
	return m.sendAccountCode(ctx, to, code, ttl, "Open Remote 注册验证码", "注册 Open Remote 账号")
}

func (m *SMTPMailer) SendInvitation(ctx context.Context, to, code string, ttl time.Duration) error {
	body := fmt.Sprintf("管理员邀请你加入 Open Remote。\r\n\r\n请连接管理员提供的服务器，在登录页选择「注册」，输入本邮箱和验证码 %s，然后设置自己的密码。无需再点「获取验证码」。\r\n\r\n验证码 %d 分钟内有效，过期请联系管理员重发。请勿向任何人提供验证码。如不认识邀请人，请忽略此邮件。\r\n", code, int(ttl/time.Minute))
	return m.sendMail(ctx, to, "Open Remote 账号邀请", body)
}

func (m *SMTPMailer) SendAccountExists(ctx context.Context, to string) error {
	return m.sendMail(ctx, to, "Open Remote 注册提醒", "你好：\r\n\r\n此邮箱已有 Open Remote 账号。若还未完成邀请验证，请使用邀请邮件中的验证码或联系管理员重发。若已设置密码，请直接登录，忘记密码可在登录页重置。\r\n\r\n如非本人操作，请忽略此邮件，你的账号不受影响。\r\n")
}

func (m *SMTPMailer) SendPasswordResetCode(ctx context.Context, to, code string, ttl time.Duration) error {
	return m.sendAccountCode(ctx, to, code, ttl, "Open Remote 密码重置验证码", "重置 Open Remote 账号的密码")
}

func (m *SMTPMailer) sendAccountCode(ctx context.Context, to, code string, ttl time.Duration, subject, action string) error {
	minutes := max(1, int(ttl.Round(time.Minute)/time.Minute))
	body := fmt.Sprintf(
		"你好：\r\n\r\n你正在%s，本次邮箱验证码为：%s\r\n\r\n验证码 %d 分钟内有效，请勿泄露给他人。如非本人操作，请忽略此邮件。\r\n",
		action, code, minutes,
	)
	return m.sendMail(ctx, to, subject, body)
}

func (m *SMTPMailer) sendMail(ctx context.Context, to, subject, body string) error {
	recipient := canonicalUser(to)
	if !validEmail(recipient) || strings.ContainsAny(recipient, "\r\n") {
		return errors.New("invalid recipient email")
	}
	message := buildPlainTextMail(m.fromHeader, recipient, subject, body, time.Now())

	sendCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	addr := net.JoinHostPort(m.host, strconv.Itoa(m.port))
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	rawConn, err := dialer.DialContext(sendCtx, "tcp", addr)
	if err != nil {
		return err
	}
	if deadline, ok := sendCtx.Deadline(); ok {
		_ = rawConn.SetDeadline(deadline)
	}

	tlsCfg := m.tlsConfig
	if tlsCfg == nil {
		tlsCfg = &tls.Config{ServerName: m.host, MinVersion: tls.VersionTLS12}
	}

	useImplicitTLS := m.tlsMode == "smtps" || (m.tlsMode == "auto" && m.port == 465)
	conn := rawConn
	if useImplicitTLS {
		tlsConn := tls.Client(rawConn, tlsCfg)
		if err := tlsConn.HandshakeContext(sendCtx); err != nil {
			rawConn.Close()
			return err
		}
		conn = tlsConn
	}

	client, err := smtp.NewClient(conn, m.host)
	if err != nil {
		conn.Close()
		return err
	}
	defer client.Close()

	if !useImplicitTLS && m.tlsMode != "none" {
		if ok, _ := client.Extension("STARTTLS"); ok {
			if err := client.StartTLS(tlsCfg); err != nil {
				return err
			}
		} else if m.tlsMode == "starttls" {
			return errors.New("SMTP server does not support STARTTLS")
		}
	}

	if m.username != "" || m.password != "" {
		auth := m.selectAuth(client)
		if err := client.Auth(auth); err != nil {
			return err
		}
	}
	if err := client.Mail(m.fromAddr); err != nil {
		return err
	}
	if err := client.Rcpt(recipient); err != nil {
		return err
	}
	wc, err := client.Data()
	if err != nil {
		return err
	}
	if _, err := wc.Write([]byte(message)); err != nil {
		wc.Close()
		return err
	}
	if err := wc.Close(); err != nil {
		return err
	}
	return client.Quit()
}

func (m *SMTPMailer) selectAuth(client *smtp.Client) smtp.Auth {
	if ok, param := client.Extension("AUTH"); ok {
		mechs := strings.Fields(strings.ToUpper(param))
		hasPlain := false
		hasLogin := false
		for _, mech := range mechs {
			mech = strings.TrimPrefix(mech, "=")
			if mech == "PLAIN" {
				hasPlain = true
			}
			if mech == "LOGIN" {
				hasLogin = true
			}
		}
		if !hasPlain && hasLogin {
			return &smtpLoginAuth{username: m.username, password: m.password}
		}
	}
	return smtp.PlainAuth("", m.username, m.password, m.host)
}

// smtpLoginAuth implements the widely used AUTH LOGIN mechanism for mail
// providers that advertise LOGIN without PLAIN.
type smtpLoginAuth struct {
	username, password string
}

func (a *smtpLoginAuth) Start(server *smtp.ServerInfo) (string, []byte, error) {
	if !server.TLS && !isLocalSMTPServer(server.Name) {
		return "", nil, errors.New("unencrypted connection")
	}
	return "LOGIN", nil, nil
}

func (a *smtpLoginAuth) Next(fromServer []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	prompt := strings.ToLower(strings.TrimSpace(string(fromServer)))
	switch {
	case strings.Contains(prompt, "username"):
		return []byte(a.username), nil
	case strings.Contains(prompt, "password"):
		return []byte(a.password), nil
	default:
		return nil, fmt.Errorf("unexpected SMTP LOGIN prompt %q", string(fromServer))
	}
}

func isLocalSMTPServer(name string) bool {
	return isLoopback(name)
}

func buildPlainTextMail(fromHeader, to, subject, body string, now time.Time) string {
	var b strings.Builder
	b.WriteString("From: ")
	b.WriteString(fromHeader)
	b.WriteString("\r\nTo: ")
	b.WriteString(to)
	b.WriteString("\r\nSubject: ")
	b.WriteString(mime.BEncoding.Encode("UTF-8", subject))
	b.WriteString("\r\nDate: ")
	b.WriteString(now.UTC().Format(time.RFC1123Z))
	b.WriteString("\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n")
	encoded := base64.StdEncoding.EncodeToString([]byte(body))
	for len(encoded) > 76 {
		b.WriteString(encoded[:76])
		b.WriteString("\r\n")
		encoded = encoded[76:]
	}
	if len(encoded) > 0 {
		b.WriteString(encoded)
		b.WriteString("\r\n")
	}
	return b.String()
}

// NewLogMailer logs verification codes via logf. Only intended for local
// loopback development when SMTP is not configured.
func NewLogMailer(logf func(format string, args ...any)) MailSender {
	return logMailer{logf: logf}
}

type logMailer struct {
	logf func(format string, args ...any)
}

func (m logMailer) SendVerificationCode(_ context.Context, to, code string, ttl time.Duration) error {
	m.logf("[dev-mail] registration code for %s: %s (valid %s)", to, code, ttl)
	return nil
}

func (m logMailer) SendAccountExists(_ context.Context, to string) error {
	m.logf("[dev-mail] %s already has an account", to)
	return nil
}

func (m logMailer) SendPasswordResetCode(_ context.Context, to, code string, ttl time.Duration) error {
	m.logf("[dev-mail] password reset code for %s: %s (valid %s)", to, code, ttl)
	return nil
}
