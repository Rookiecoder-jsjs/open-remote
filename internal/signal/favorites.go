// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// MaxAccountFavorites is how many partner devices one account may bookmark.
const MaxAccountFavorites = 64

var (
	errFavoriteNotFound = errors.New("收藏设备不存在")
	errFavoriteExists   = errors.New("该设备已在收藏列表中")
	errFavoritesFull    = errors.New("收藏设备数量已达上限")
)

type storedFavorite struct {
	AssistID      string `json:"assistId"`
	Alias         string `json:"alias,omitempty"`
	SavedCodeEnc  string `json:"savedCodeEnc,omitempty"`
	LastKnownName string `json:"lastKnownName,omitempty"`
	LastKnownOS   string `json:"lastKnownOs,omitempty"`
	VerifiedOnce  bool   `json:"verifiedOnce,omitempty"`
	AddedAt       int64  `json:"addedAt"`
	LastUsedAt    int64  `json:"lastUsedAt,omitempty"`
}

// FavoriteDevice is the API representation returned to the owning account.
// Saved verification codes are never sent back in plaintext.
type FavoriteDevice struct {
	AssistID      string `json:"assistId"`
	Alias         string `json:"alias,omitempty"`
	Name          string `json:"name,omitempty"`
	Platform      string `json:"platform,omitempty"`
	Online        bool   `json:"online"`
	Busy          bool   `json:"busy"`
	AcceptsAssist bool   `json:"acceptsAssist"`
	HasSavedCode  bool   `json:"hasSavedCode"`
	AddedAt       int64  `json:"addedAt"`
	LastUsedAt    int64  `json:"lastUsedAt,omitempty"`
}

func (s *AccountStore) favoritesPath(user string) string {
	return filepath.Join(s.directory, "favorites", userStorageKey(user)+".json")
}

func (s *AccountStore) loadFavoritesLocked(user string) ([]storedFavorite, error) {
	var list []storedFavorite
	err := readJSON(s.favoritesPath(user), &list)
	if errors.Is(err, os.ErrNotExist) {
		return []storedFavorite{}, nil
	}
	if err != nil {
		return nil, err
	}
	return list, nil
}

func (s *AccountStore) saveFavoritesLocked(user string, list []storedFavorite) error {
	return atomicJSON(s.favoritesPath(user), list)
}

func (s *AccountStore) listFavorites(user string) ([]storedFavorite, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.loadFavoritesLocked(user)
}

func (s *AccountStore) getFavoriteCode(user, assistID string) (string, bool) {
	s.mu.Lock()
	list, err := s.loadFavoritesLocked(user)
	s.mu.Unlock()
	if err != nil {
		return "", false
	}
	for _, f := range list {
		if f.AssistID == assistID && f.SavedCodeEnc != "" {
			plain, err := s.decryptSecret(f.SavedCodeEnc)
			if err != nil {
				return "", false
			}
			return plain, true
		}
	}
	return "", false
}

func (s *AccountStore) addFavorite(owner identity, assistID, alias, code, knownName, knownOS string, now time.Time) (storedFavorite, error) {
	var enc string
	var err error
	if code != "" {
		enc, err = s.encryptSecret(code)
		if err != nil {
			return storedFavorite{}, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.alive(owner) {
		return storedFavorite{}, errBadCredentials
	}
	user := owner.User
	list, err := s.loadFavoritesLocked(user)
	if err != nil {
		return storedFavorite{}, err
	}
	for _, f := range list {
		if f.AssistID == assistID {
			return storedFavorite{}, errFavoriteExists
		}
	}
	if len(list) >= MaxAccountFavorites {
		return storedFavorite{}, errFavoritesFull
	}
	entry := storedFavorite{
		AssistID:      assistID,
		Alias:         alias,
		SavedCodeEnc:  enc,
		LastKnownName: knownName,
		LastKnownOS:   knownOS,
		AddedAt:       now.Unix(),
	}
	list = append(list, entry)
	if err := s.saveFavoritesLocked(user, list); err != nil {
		return storedFavorite{}, err
	}
	return entry, nil
}

func (s *AccountStore) updateFavorite(user, assistID string, alias *string, code *string, clearCode bool) (storedFavorite, error) {
	var enc string
	var err error
	if code != nil && *code != "" && !clearCode {
		enc, err = s.encryptSecret(*code)
		if err != nil {
			return storedFavorite{}, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	list, err := s.loadFavoritesLocked(user)
	if err != nil {
		return storedFavorite{}, err
	}
	for i := range list {
		if list[i].AssistID != assistID {
			continue
		}
		if alias != nil {
			list[i].Alias = *alias
		}
		if clearCode {
			list[i].SavedCodeEnc = ""
		} else if code != nil {
			if *code == "" {
				list[i].SavedCodeEnc = ""
			} else {
				list[i].SavedCodeEnc = enc
			}
		}
		if err := s.saveFavoritesLocked(user, list); err != nil {
			return storedFavorite{}, err
		}
		return list[i], nil
	}
	return storedFavorite{}, errFavoriteNotFound
}

func (s *AccountStore) removeFavorite(user, assistID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	list, err := s.loadFavoritesLocked(user)
	if err != nil {
		return err
	}
	idx := slices.IndexFunc(list, func(f storedFavorite) bool { return f.AssistID == assistID })
	if idx < 0 {
		return errFavoriteNotFound
	}
	list = slices.Delete(list, idx, idx+1)
	return s.saveFavoritesLocked(user, list)
}

func (s *AccountStore) touchFavorite(user, assistID, name, platform string, now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	list, err := s.loadFavoritesLocked(user)
	if err != nil {
		return
	}
	for i := range list {
		if list[i].AssistID == assistID {
			list[i].VerifiedOnce = true
			list[i].LastUsedAt = now.Unix()
			if name != "" {
				list[i].LastKnownName = name
			}
			if platform != "" {
				list[i].LastKnownOS = platform
			}
			_ = s.saveFavoritesLocked(user, list)
			return
		}
	}
}

func (b *broker) buildFavoriteView(fav storedFavorite) FavoriteDevice {
	view := FavoriteDevice{
		AssistID:     fav.AssistID,
		Alias:        fav.Alias,
		Name:         fav.LastKnownName,
		Platform:     fav.LastKnownOS,
		HasSavedCode: fav.SavedCodeEnc != "",
		AddedAt:      fav.AddedAt,
		LastUsedAt:   fav.LastUsedAt,
	}
	idx, dev, ok := b.config.Accounts.lookupAssistIndex(fav.AssistID)
	if !ok {
		return view
	}
	assistEnabled := b.config.Accounts.isAssistEnabled(idx.User, idx.DeviceID)
	// Privacy rule: when the partner has turned off remote assistance,
	// outsiders always see the device as offline / unavailable.
	if !assistEnabled {
		if fav.VerifiedOnce {
			if dev.Platform != "" {
				view.Platform = dev.Platform
			}
			if dev.Name != "" {
				view.Name = dev.Name
			}
		}
		return view
	}
	view.AcceptsAssist = true
	if dev.Platform != "" {
		view.Platform = dev.Platform
	}
	if dev.Name != "" {
		view.Name = dev.Name
	}
	b.mu.Lock()
	host := b.devices[idx.User+"/"+idx.DeviceID+hostKeySuffix]
	if host != nil && b.config.Accounts.alive(host.owner) && !host.controllerOnly && host.device.Accepts {
		view.Online = true
		view.Busy = host.busy || b.lanBusyLocked(idx.User+"/"+idx.DeviceID)
		if host.device.Platform != "" {
			view.Platform = host.device.Platform
		}
	}
	b.mu.Unlock()
	return view
}

// ---- HTTP handlers ----

func (b *broker) listAccountFavorites(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	list, err := b.config.Accounts.listFavorites(id.User)
	if err != nil {
		accountError(w, 503, "无法读取收藏列表")
		return
	}
	views := make([]FavoriteDevice, 0, len(list))
	for _, fav := range list {
		views = append(views, b.buildFavoriteView(fav))
	}
	slices.SortFunc(views, func(a, d FavoriteDevice) int {
		if a.Online != d.Online {
			if a.Online {
				return -1
			}
			return 1
		}
		if a.LastUsedAt != d.LastUsedAt {
			if a.LastUsedAt > d.LastUsedAt {
				return -1
			}
			return 1
		}
		return int(d.AddedAt - a.AddedAt)
	})
	writeJSON(w, http.StatusOK, views)
}

func (b *broker) addAccountFavorite(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	if !b.admit("favorites", id.User) || !b.admit("favorites_ip", b.requestIP(r)) {
		accountError(w, 429, "操作过于频繁，请稍后再试")
		return
	}
	var input struct {
		AssistID string `json:"assistId"`
		Code     string `json:"code,omitempty"`
		Alias    string `json:"alias,omitempty"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	assistID := normalizeAssistID(input.AssistID)
	if !assistIDRule.MatchString(assistID) {
		accountError(w, 400, "请输入 9 位伙伴设备 ID")
		return
	}
	alias := strings.TrimSpace(input.Alias)
	if alias != "" && !validDeviceName(alias) {
		accountError(w, 400, "备注名称需为 1–48 个字符")
		return
	}
	code := strings.TrimSpace(input.Code)
	if code != "" && !validVerifyCodeInput(code) {
		accountError(w, 400, "设备验证码格式无效")
		return
	}
	idx, dev, found := b.config.Accounts.lookupAssistIndex(assistID)
	if !found {
		accountError(w, 404, "未找到该设备 ID")
		return
	}
	if idx.User == id.User && idx.DeviceID == id.Device {
		accountError(w, 400, "不能收藏当前本机设备")
		return
	}
	var knownName, knownOS string
	if b.config.Accounts.isAssistEnabled(idx.User, idx.DeviceID) {
		knownName, knownOS = dev.Name, dev.Platform
	}
	entry, err := b.config.Accounts.addFavorite(id, assistID, alias, code, knownName, knownOS, time.Now())
	switch {
	case errors.Is(err, errBadCredentials):
		accountError(w, 401, "请重新登录")
		return
	case errors.Is(err, errFavoriteExists):
		accountError(w, 409, err.Error())
		return
	case errors.Is(err, errFavoritesFull):
		accountError(w, 409, err.Error())
		return
	case err != nil:
		accountError(w, 503, "无法添加收藏设备")
		return
	}
	b.devicesChanged(id.User)
	writeJSON(w, http.StatusCreated, b.buildFavoriteView(entry))
}

func (b *broker) updateAccountFavorite(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	assistID := normalizeAssistID(r.PathValue("assistId"))
	if !assistIDRule.MatchString(assistID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	var input struct {
		Alias     *string `json:"alias,omitempty"`
		Code      *string `json:"code,omitempty"`
		ClearCode bool    `json:"clearCode,omitempty"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	if input.Alias != nil {
		trimmed := strings.TrimSpace(*input.Alias)
		if trimmed != "" && !validDeviceName(trimmed) {
			accountError(w, 400, "备注名称需为 1–48 个字符")
			return
		}
		input.Alias = &trimmed
	}
	if input.Code != nil {
		trimmed := strings.TrimSpace(*input.Code)
		if trimmed != "" && !validVerifyCodeInput(trimmed) {
			accountError(w, 400, "设备验证码格式无效")
			return
		}
		input.Code = &trimmed
	}
	entry, err := b.config.Accounts.updateFavorite(id.User, assistID, input.Alias, input.Code, input.ClearCode)
	if errors.Is(err, errFavoriteNotFound) {
		accountError(w, 404, err.Error())
		return
	}
	if err != nil {
		accountError(w, 503, "无法更新收藏设备")
		return
	}
	b.devicesChanged(id.User)
	writeJSON(w, http.StatusOK, b.buildFavoriteView(entry))
}

func (b *broker) removeAccountFavorite(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	assistID := normalizeAssistID(r.PathValue("assistId"))
	if !assistIDRule.MatchString(assistID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	err := b.config.Accounts.removeFavorite(id.User, assistID)
	if errors.Is(err, errFavoriteNotFound) {
		accountError(w, 404, err.Error())
		return
	}
	if err != nil {
		accountError(w, 503, "无法移除收藏设备")
		return
	}
	b.devicesChanged(id.User)
	w.WriteHeader(http.StatusNoContent)
}
