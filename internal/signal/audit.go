// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"encoding/json"

	"log"

	"os"
	"path/filepath"

	"time"
)

// AuditEvent is one line of account-dir/events.jsonl.
type AuditEvent struct {
	sessionSources
	Time int64  `json:"time"`
	Type string `json:"type"`
	// User is the account the event is about; Actor is the administrator
	// when an administrator did it.
	User     string `json:"user,omitempty"`
	Actor    string `json:"actor,omitempty"`
	IP       string `json:"ip,omitempty"`
	Device   string `json:"device,omitempty"`
	Detail   string `json:"detail,omitempty"`
	Reason   string `json:"reason,omitempty"`
	Duration int64  `json:"duration,omitempty"` // seconds, for session_end
}

// Audit event types.
var auditTypes = []string{
	"register", "password_reset", "login", "login_failed", "account_locked",
	"2fa_enabled", "2fa_disabled", "2fa_recovery_regenerated", "2fa_reset",
	"session_start", "session_end", "device_bind", "device_remove",
	"admin_disable", "admin_enable", "admin_unlock", "admin_logout", "admin_reset_2fa",
	"admin_kick_device", "admin_remove_device", "admin_end_session",
	"admin_push_notification", "admin_delete_notification", "admin_wallpaper_upload", "admin_relay_policy",
	"admin_registration", "admin_create_account", "admin_resend_invitation", "admin_revoke_invitation", "admin_delete_account", "admin_delete_failed",
}

func (s *AccountStore) auditPath() string { return filepath.Join(s.directory, "events.jsonl") }

// audit appends one event. Failures are logged and never block the action.
func (s *AccountStore) audit(event AuditEvent) {
	if s == nil {
		return
	}
	if event.Time == 0 {
		event.Time = time.Now().Unix()
	}
	line, err := json.Marshal(event)
	if err != nil {
		return
	}
	s.auditMu.Lock()
	defer s.auditMu.Unlock()
	file, err := os.OpenFile(s.auditPath(), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		log.Printf("audit log: %v", err)
		return
	}
	defer file.Close()
	if _, err := file.Write(append(line, '\n')); err != nil {
		log.Printf("audit log: %v", err)
	}
}

// AuditQuery filters the log; newest events come first.
type AuditQuery struct {
	IP, Sort, Order string
	User            string
	Type            string
	Offset          int
	Limit           int
}
