// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"
)

func (b *broker) sendResetCode(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	mailer, ok := b.config.Mailer.(passwordResetMailer)
	if !ok {
		accountError(w, 503, "服务器未配置密码重置邮件")
		return
	}
	if !b.admit("email_code", b.requestIP(r)) {
		accountError(w, 429, "请求过多，请稍后再试")
		return
	}
	var input struct {
		Email       string `json:"email"`
		CaptchaID   string `json:"captchaId"`
		CaptchaCode string `json:"captchaCode"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	email := canonicalUser(input.Email)
	if !validEmail(email) {
		accountError(w, 400, "请输入有效的邮箱地址")
		return
	}
	now := time.Now()
	if !b.captchas.verify(input.CaptchaID, input.CaptchaCode, now) {
		accountError(w, 400, "图形验证码错误或已过期")
		return
	}
	select {
	case b.resetMailSlots <- struct{}{}:
	default:
		accountError(w, 503, "邮件服务繁忙，请稍后再试")
		return
	}
	code, err := b.resetCodes.beginSend(email, now)
	if err != nil {
		<-b.resetMailSlots
		if errors.Is(err, errEmailCodeRate) {
			accountError(w, 429, err.Error())
		} else {
			accountError(w, 503, "邮件服务繁忙，请稍后再试")
		}
		return
	}
	// Return the same response without waiting for SMTP or revealing whether
	// the mailbox is registered. Only existing accounts can receive a code.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 15*time.Second)
	go func() {
		defer cancel()
		defer func() { <-b.resetMailSlots }()
		record, err := b.config.Accounts.readRecord(email)
		exists := err == nil && !record.Deleting && !record.Invited
		if exists {
			err = mailer.SendPasswordResetCode(ctx, email, code, emailCodeTTL)
		}
		if exists && err != nil {
			log.Print("password reset email could not be sent")
		}
		if err != nil || !exists {
			code = ""
		}
		_, _ = b.resetCodes.finishSend(email, code, now, true)
	}()
	writeJSON(w, http.StatusOK, map[string]any{
		"expires":  now.Add(emailCodeTTL).Unix(),
		"cooldown": int(emailCodeCooldown / time.Second),
	})
}

func (b *broker) resetAccountPassword(w http.ResponseWriter, r *http.Request) {
	if b.config.Accounts == nil {
		accountError(w, 404, "服务器未启用账号功能")
		return
	}
	if !b.admit("credentials", b.requestIP(r)) {
		accountError(w, 429, "尝试次数过多，请稍后再试")
		return
	}
	var input struct {
		Email    string `json:"email"`
		Code     string `json:"code"`
		Password string `json:"password"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	email := canonicalUser(input.Email)
	if !validEmail(email) {
		accountError(w, 400, "请输入有效的邮箱地址")
		return
	}
	if !emailCodeRule.MatchString(strings.TrimSpace(input.Code)) {
		accountError(w, 400, "请输入 6 位邮箱验证码")
		return
	}
	if n := utf8.RuneCountInString(input.Password); n < MinPasswordLength || n > MaxPasswordLength {
		accountError(w, 400, fmt.Sprintf("密码需为 %d–%d 位", MinPasswordLength, MaxPasswordLength))
		return
	}
	select {
	case b.passwordChecks <- struct{}{}:
		defer func() { <-b.passwordChecks }()
	default:
		accountError(w, 429, "账号服务正忙，请稍后再试")
		return
	}
	b.config.Accounts.deleteMu.RLock()
	defer b.config.Accounts.deleteMu.RUnlock()
	if !b.resetCodes.verifyAndConsume(email, input.Code, time.Now()) {
		accountError(w, 400, "邮箱验证码错误或已过期")
		return
	}
	if err := b.config.Accounts.resetPassword(email, input.Password); err != nil {
		accountError(w, 503, "密码重置失败，请重新获取验证码")
		return
	}
	b.config.Accounts.audit(AuditEvent{Type: "password_reset", User: email, IP: b.clientIP(r)})
	b.endOtherSessions(email, "")
	w.WriteHeader(http.StatusNoContent)
}
