// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
)

const (
	relayPolicyFileName     = "relay-policy.json"
	legacyRelayListFileName = "relay-list.json"
)

// RelayPolicy modes configured in /admin -> Config.
//
// The policy decides which sessions may receive TURN credentials (never
// overriding the hard CLI -disable-relay flag and never cancelling -relay-only
// for allowed sessions):
//   - auto:      everyone may use relay (P2P preferred, default)
//   - whitelist: only listed accounts may use relay; all others are direct-only
//   - blacklist: listed accounts are direct-only; all others may use relay
//   - disabled:  everyone is direct-only (runtime kill-switch)
const (
	RelayPolicyAuto      = "auto"
	RelayPolicyWhitelist = "whitelist"
	RelayPolicyBlacklist = "blacklist"
	RelayPolicyDisabled  = "disabled"
)

type RelayPolicy struct {
	Mode  string   `json:"mode"`
	Users []string `json:"users"`
}

var errInvalidRelayPolicy = errors.New("invalid relay policy")

func (s *AccountStore) relayPolicyPath() string {
	return filepath.Join(s.directory, relayPolicyFileName)
}

func (s *AccountStore) legacyRelayListPath() string {
	return filepath.Join(s.directory, legacyRelayListFileName)
}

// loadRelayPolicy loads the stored relay policy on startup. Missing files keep
// upgrades in auto mode; unreadable, corrupted or unrecognized policy files
// fail closed to disabled so a restricted server never silently opens TURN.
func loadRelayPolicy(directory string) RelayPolicy {
	path := filepath.Join(directory, relayPolicyFileName)
	var stored RelayPolicy
	err := readJSON(path, &stored)
	if errors.Is(err, os.ErrNotExist) {
		err = readJSON(filepath.Join(directory, legacyRelayListFileName), &stored)
		if errors.Is(err, os.ErrNotExist) {
			return RelayPolicy{Mode: RelayPolicyAuto, Users: []string{}}
		}
	}
	if err != nil {
		return RelayPolicy{Mode: RelayPolicyDisabled, Users: []string{}}
	}
	switch stored.Mode {
	case "", RelayPolicyAuto:
		stored.Mode = RelayPolicyAuto
	case RelayPolicyWhitelist, RelayPolicyBlacklist, RelayPolicyDisabled:
	default:
		return RelayPolicy{Mode: RelayPolicyDisabled, Users: []string{}}
	}
	users := normalizeRelayPolicyUsers(stored.Users)
	clean := make([]string, 0, len(users))
	for _, user := range users {
		if validEmail(user) {
			clean = append(clean, user)
		}
	}
	stored.Users = clean
	return stored
}

// RelayPolicy returns a defensive copy of the current runtime relay policy.
func (s *AccountStore) RelayPolicy() RelayPolicy {
	s.mu.Lock()
	defer s.mu.Unlock()
	return cloneRelayPolicy(s.relayPolicy)
}

// SetRelayPolicy validates, persists and caches the runtime relay policy.
func (s *AccountStore) SetRelayPolicy(policy RelayPolicy) (RelayPolicy, error) {
	switch policy.Mode {
	case RelayPolicyAuto, RelayPolicyWhitelist, RelayPolicyBlacklist, RelayPolicyDisabled:
	default:
		return RelayPolicy{}, fmt.Errorf("%w: 无效的中继策略模式", errInvalidRelayPolicy)
	}
	users := normalizeRelayPolicyUsers(policy.Users)
	limit := s.maxAccounts
	if limit < DefaultMaxAccounts {
		limit = DefaultMaxAccounts
	}
	if len(users) > limit {
		return RelayPolicy{}, fmt.Errorf("%w: 名单账号数量超出上限", errInvalidRelayPolicy)
	}
	for _, user := range users {
		if !validEmail(user) {
			return RelayPolicy{}, fmt.Errorf("%w: 无效的账号：%s", errInvalidRelayPolicy, user)
		}
	}

	s.deleteMu.RLock()
	defer s.deleteMu.RUnlock()
	s.mu.Lock()
	defer s.mu.Unlock()

	for _, user := range users {
		record, err := s.readRecord(user)
		if errors.Is(err, os.ErrNotExist) {
			return RelayPolicy{}, fmt.Errorf("%w: 账号不存在：%s", errInvalidRelayPolicy, user)
		}
		if err != nil {
			return RelayPolicy{}, err
		}
		if record.Deleting {
			return RelayPolicy{}, fmt.Errorf("%w: 账号正在删除：%s", errInvalidRelayPolicy, user)
		}
	}

	next := RelayPolicy{Mode: policy.Mode, Users: users}
	if err := atomicJSON(s.relayPolicyPath(), next); err != nil {
		return RelayPolicy{}, err
	}
	_ = os.Remove(s.legacyRelayListPath())
	s.relayPolicy = next
	return cloneRelayPolicy(next), nil
}

// removeRelayPolicyUserLocked strips a deleted account from the relay policy so
// future saves never fail on stale emails and a replacement account never
// inherits previous relay permissions. Caller holds s.deleteMu (write) and s.mu.
func (s *AccountStore) removeRelayPolicyUserLocked(user string) error {
	target := canonicalUser(user)
	if !slices.Contains(s.relayPolicy.Users, target) {
		return nil
	}
	filtered := make([]string, 0, len(s.relayPolicy.Users)-1)
	for _, existing := range s.relayPolicy.Users {
		if existing != target {
			filtered = append(filtered, existing)
		}
	}
	next := RelayPolicy{Mode: s.relayPolicy.Mode, Users: filtered}
	if err := atomicJSON(s.relayPolicyPath(), next); err != nil {
		return err
	}
	_ = os.Remove(s.legacyRelayListPath())
	s.relayPolicy = next
	return nil
}

// relayAllowed reports whether the session is permitted to receive TURN
// credentials and names the active policy mode for diagnostics.
//
// CLI -disable-relay is a hard deployment ceiling and always denies TURN.
// Otherwise the runtime /admin policy applies:
//   - auto:      allowed
//   - disabled:  denied
//   - whitelist: allowed only when the initiating viewer account is listed
//     (accountless pairing-code sessions are denied)
//   - blacklist: denied if either the initiating viewer or the host account
//     is listed (prevents blacklisted accounts from bypassing via assistance)
func (b *broker) relayAllowed(request joinRequest) (bool, string) {
	if b.config.RelayDisabled {
		return false, "hard_disabled"
	}
	if b.config.Accounts == nil {
		return true, RelayPolicyAuto
	}
	policy := b.config.Accounts.RelayPolicy()
	switch policy.Mode {
	case RelayPolicyAuto:
		return true, RelayPolicyAuto
	case RelayPolicyDisabled:
		return false, RelayPolicyDisabled
	case RelayPolicyWhitelist:
		viewer := canonicalUser(request.viewerIdentity.User)
		return viewer != "" && slices.Contains(policy.Users, viewer), RelayPolicyWhitelist
	case RelayPolicyBlacklist:
		viewer := canonicalUser(request.viewerIdentity.User)
		host := canonicalUser(request.hostUser)
		if (viewer != "" && slices.Contains(policy.Users, viewer)) ||
			(host != "" && slices.Contains(policy.Users, host)) {
			return false, RelayPolicyBlacklist
		}
		return true, RelayPolicyBlacklist
	default:
		return false, RelayPolicyDisabled
	}
}

func (b *broker) effectiveRelayMode() string {
	if b.config.RelayDisabled {
		return "hard_disabled"
	}
	if b.config.Accounts == nil {
		return RelayPolicyAuto
	}
	return b.config.Accounts.RelayPolicy().Mode
}

func cloneRelayPolicy(policy RelayPolicy) RelayPolicy {
	users := make([]string, len(policy.Users))
	copy(users, policy.Users)
	return RelayPolicy{Mode: policy.Mode, Users: users}
}

func normalizeRelayPolicyUsers(users []string) []string {
	seen := make(map[string]bool, len(users))
	out := make([]string, 0, len(users))
	for _, raw := range users {
		user := canonicalUser(raw)
		if user == "" || seen[user] {
			continue
		}
		seen[user] = true
		out = append(out, user)
	}
	sort.Strings(out)
	return out
}
