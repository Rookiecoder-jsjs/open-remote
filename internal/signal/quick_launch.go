// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	MaxQuickLaunchApps        = 32
	maxQuickLaunchCatalogApps = 500
	maxQuickLaunchIconBytes   = 24 << 10
	maxQuickLaunchIconDim     = 256
	maxQuickLaunchCatalogBody = 6 << 20
	maxQuickLaunchPutBody     = 2 << 20
	catalogCacheTTL           = 60 * time.Second
	catalogIconKeepTTL        = 10 * time.Minute
	catalogWaitTimeout        = 8 * time.Second
)

var (
	quickLaunchAppIDRule    = regexp.MustCompile(`^(mac|win):[a-f0-9]{16,32}$`)
	quickLaunchIconHashRule = regexp.MustCompile(`^[a-f0-9]{16,64}$`)
)

// QuickLaunchApp is one pinned app on an account-bound device.
type QuickLaunchApp struct {
	AppID    string `json:"appId"`
	Name     string `json:"name"`
	IconHash string `json:"iconHash,omitempty"`
	AddedAt  int64  `json:"addedAt,omitempty"`
}

// CatalogApp is one discovered app returned by an online desktop host.
type CatalogApp struct {
	AppID    string `json:"appId"`
	Name     string `json:"name"`
	IconHash string `json:"iconHash,omitempty"`
	IconPng  string `json:"iconPng,omitempty"`
}

type appCatalogResult struct {
	apps []CatalogApp
	err  string
}

type appCatalogWaiter struct {
	user     string
	deviceID string
	ch       chan appCatalogResult
}

type cachedAppCatalog struct {
	fetchedAt time.Time
	apps      []CatalogApp
	icons     map[string][]byte
}

func validQuickLaunchName(name string) bool {
	trimmed := strings.TrimSpace(name)
	return trimmed != "" && utf8.RuneCountInString(trimmed) <= 80 && strings.IndexFunc(trimmed, unicode.IsControl) < 0
}

func decodeQuickLaunchIcon(b64 string) ([]byte, string, bool) {
	if b64 == "" || len(b64) > base64.StdEncoding.EncodedLen(maxQuickLaunchIconBytes)+4 {
		return nil, "", false
	}
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(raw) < 8 || len(raw) > maxQuickLaunchIconBytes {
		return nil, "", false
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(raw))
	if err != nil || cfg.Width < 1 || cfg.Height < 1 || cfg.Width > maxQuickLaunchIconDim || cfg.Height > maxQuickLaunchIconDim {
		return nil, "", false
	}
	sum := sha256.Sum256(raw)
	return raw, hex.EncodeToString(sum[:16]), true
}

func (s *AccountStore) quickLaunchPath(user, id string) string {
	return filepath.Join(s.directory, "quicklaunch", userStorageKey(user), id+".json")
}

func (s *AccountStore) quickLaunchIconsDir(user, id string) string {
	return filepath.Join(s.directory, "quicklaunch_icons", userStorageKey(user), id)
}

func (s *AccountStore) quickLaunchIconPath(user, id, hash string) string {
	return filepath.Join(s.quickLaunchIconsDir(user, id), hash+".png")
}

func (s *AccountStore) quickLaunchVersion(user, id string) string {
	if !deviceRule.MatchString(id) {
		return ""
	}
	info, err := os.Stat(s.quickLaunchPath(user, id))
	if err != nil || !info.Mode().IsRegular() {
		return ""
	}
	return modifiedVersion(info.ModTime())
}

func (s *AccountStore) deviceExists(user, id string) bool {
	if !deviceRule.MatchString(id) {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := os.Stat(filepath.Join(s.deviceFolder(user), id+".json"))
	return err == nil
}

func (s *AccountStore) loadQuickLaunchLocked(user, id string) ([]QuickLaunchApp, error) {
	var list []QuickLaunchApp
	err := readJSON(s.quickLaunchPath(user, id), &list)
	if errors.Is(err, os.ErrNotExist) {
		return []QuickLaunchApp{}, nil
	}
	if err != nil {
		return nil, err
	}
	if list == nil {
		return []QuickLaunchApp{}, nil
	}
	return list, nil
}

func (s *AccountStore) saveQuickLaunchLocked(user, id string, list []QuickLaunchApp, icons map[string][]byte) error {
	path := s.quickLaunchPath(user, id)
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	iconsDir := s.quickLaunchIconsDir(user, id)
	if err := os.MkdirAll(iconsDir, 0700); err != nil {
		return err
	}
	keep := make(map[string]bool, len(list))
	for i := range list {
		if list[i].IconHash == "" {
			continue
		}
		keep[list[i].IconHash] = true
		if raw := icons[list[i].IconHash]; len(raw) > 0 {
			iconPath := s.quickLaunchIconPath(user, id, list[i].IconHash)
			if err := atomicWrite(iconPath, func(w io.Writer) error {
				_, err := w.Write(raw)
				return err
			}); err != nil {
				return err
			}
		} else if _, err := os.Stat(s.quickLaunchIconPath(user, id, list[i].IconHash)); err != nil {
			delete(keep, list[i].IconHash)
			list[i].IconHash = ""
		}
	}
	if err := atomicJSON(path, list); err != nil {
		return err
	}
	if entries, err := os.ReadDir(iconsDir); err == nil {
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".png") {
				continue
			}
			hash := strings.TrimSuffix(e.Name(), ".png")
			if !keep[hash] {
				_ = os.Remove(filepath.Join(iconsDir, e.Name()))
			}
		}
	}
	return nil
}

func (b *broker) listDeviceApps(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !deviceRule.MatchString(deviceID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	if !b.config.Accounts.deviceExists(owner.User, deviceID) {
		accountError(w, 404, "设备不存在")
		return
	}
	refresh := r.URL.Query().Get("refresh") == "1"
	key := owner.User + "/" + deviceID
	reqID, err := randomHex(16)
	if err != nil {
		accountError(w, 503, "无法创建扫描请求")
		return
	}
	waiter := &appCatalogWaiter{user: owner.User, deviceID: deviceID, ch: make(chan appCatalogResult, 1)}
	b.mu.Lock()
	presence := b.devices[key]
	host := b.devices[key+hostKeySuffix]
	if presence != nil && !b.config.Accounts.alive(presence.owner) {
		presence = nil
	}
	if host != nil && !b.config.Accounts.alive(host.owner) {
		host = nil
	}
	if host == nil || host.controllerOnly || !host.device.Accepts {
		b.mu.Unlock()
		if presence != nil {
			accountError(w, 409, "对方尚未开启同账号控制")
			return
		}
		accountError(w, 409, "设备离线，无法获取应用列表")
		return
	}
	if presence == nil {
		b.mu.Unlock()
		accountError(w, 409, "目标设备暂不支持获取应用列表")
		return
	}
	if cached := b.appCatalogs[key]; !refresh && cached != nil && time.Since(cached.fetchedAt) < catalogCacheTTL {
		b.mu.Unlock()
		writeJSON(w, http.StatusOK, map[string]any{"apps": cached.apps})
		return
	}
	b.mu.Unlock()
	if !b.admit("apps_scan", owner.User) {
		accountError(w, 429, "操作过于频繁，请稍后再试")
		return
	}
	b.mu.Lock()
	if b.devices[key] != presence {
		b.mu.Unlock()
		accountError(w, 409, "设备离线，无法获取应用列表")
		return
	}
	b.appRequests[reqID] = waiter
	select {
	case presence.listApps <- reqID:
	default:
		delete(b.appRequests, reqID)
		b.mu.Unlock()
		accountError(w, 429, "目标设备扫描队列正忙，请稍后再试")
		return
	}
	b.mu.Unlock()

	defer func() {
		b.mu.Lock()
		delete(b.appRequests, reqID)
		b.mu.Unlock()
	}()

	timer := time.NewTimer(catalogWaitTimeout)
	defer timer.Stop()
	select {
	case res := <-waiter.ch:
		if res.err != "" {
			accountError(w, 502, res.err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"apps": res.apps})
	case <-timer.C:
		accountError(w, 504, "获取应用列表超时，请确认目标设备版本支持该功能")
	case <-r.Context().Done():
	}
}

func (b *broker) submitDeviceAppsCatalog(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !deviceRule.MatchString(deviceID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	key := owner.User + "/" + deviceID
	b.mu.Lock()
	live := b.devices[key]
	if live == nil {
		live = b.devices[key+hostKeySuffix]
	}
	if live == nil || live.owner.key != owner.key || !b.config.Accounts.alive(owner) {
		b.mu.Unlock()
		accountError(w, 403, "应用目录只能由设备当前登录的客户端上传")
		return
	}
	b.mu.Unlock()

	control := http.NewResponseController(w)
	_ = control.SetReadDeadline(time.Now().Add(10 * time.Second))
	defer control.SetReadDeadline(time.Time{})

	var input struct {
		RequestID string       `json:"requestId,omitempty"`
		Error     string       `json:"error,omitempty"`
		Apps      []CatalogApp `json:"apps"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxQuickLaunchCatalogBody))
	if decoder.Decode(&input) != nil || decoder.Decode(new(json.RawMessage)) != io.EOF {
		accountError(w, 400, "应用目录格式无效")
		return
	}
	if len(input.Apps) > maxQuickLaunchCatalogApps {
		accountError(w, 400, "应用数量超出限制")
		return
	}
	if input.Error != "" {
		b.resolveAppCatalogRequest(owner.User, deviceID, input.RequestID, appCatalogResult{err: input.Error})
		w.WriteHeader(http.StatusNoContent)
		return
	}

	seen := make(map[string]bool, len(input.Apps))
	apps := make([]CatalogApp, 0, len(input.Apps))
	icons := make(map[string][]byte, len(input.Apps))
	for _, app := range input.Apps {
		name := strings.TrimSpace(app.Name)
		if !quickLaunchAppIDRule.MatchString(app.AppID) || seen[app.AppID] || !validQuickLaunchName(name) {
			continue
		}
		seen[app.AppID] = true
		entry := CatalogApp{AppID: app.AppID, Name: name}
		if app.IconPng != "" {
			if raw, hash, valid := decodeQuickLaunchIcon(app.IconPng); valid {
				entry.IconHash = hash
				entry.IconPng = app.IconPng
				icons[hash] = raw
			}
		}
		apps = append(apps, entry)
	}

	now := time.Now()
	b.mu.Lock()
	// The account may have been removed while reading the catalog body.
	if !b.config.Accounts.alive(owner) {
		b.mu.Unlock()
		accountError(w, 401, "请重新登录")
		return
	}
	if len(b.appCatalogs) >= 256 {
		for k, v := range b.appCatalogs {
			if now.Sub(v.fetchedAt) > catalogIconKeepTTL {
				delete(b.appCatalogs, k)
			}
		}
		if len(b.appCatalogs) >= 256 {
			clear(b.appCatalogs)
		}
	}
	b.appCatalogs[key] = &cachedAppCatalog{fetchedAt: now, apps: apps, icons: icons}
	b.mu.Unlock()

	b.resolveAppCatalogRequest(owner.User, deviceID, input.RequestID, appCatalogResult{apps: apps})
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) resolveAppCatalogRequest(user, deviceID, reqID string, res appCatalogResult) {
	if reqID == "" {
		return
	}
	b.mu.Lock()
	waiter := b.appRequests[reqID]
	if waiter != nil && (waiter.user != user || waiter.deviceID != deviceID) {
		waiter = nil
	}
	b.mu.Unlock()
	if waiter != nil {
		select {
		case waiter.ch <- res:
		default:
		}
	}
}

func (b *broker) getQuickLaunch(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !b.config.Accounts.deviceExists(owner.User, deviceID) {
		accountError(w, 404, "设备不存在")
		return
	}
	store := b.config.Accounts
	store.mu.Lock()
	list, err := store.loadQuickLaunchLocked(owner.User, deviceID)
	version := store.quickLaunchVersion(owner.User, deviceID)
	store.mu.Unlock()
	if err != nil {
		accountError(w, 503, "无法读取快捷启动列表")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": list, "version": version})
}

func (b *broker) putQuickLaunch(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !b.config.Accounts.deviceExists(owner.User, deviceID) {
		accountError(w, 404, "设备不存在")
		return
	}
	if !b.admit("quick_launch", owner.User) {
		accountError(w, 429, "操作过于频繁，请稍后再试")
		return
	}
	control := http.NewResponseController(w)
	_ = control.SetReadDeadline(time.Now().Add(8 * time.Second))
	defer control.SetReadDeadline(time.Time{})

	var input struct {
		Version *string `json:"version"`
		Items   []struct {
			AppID    string `json:"appId"`
			Name     string `json:"name,omitempty"`
			IconHash string `json:"iconHash,omitempty"`
		} `json:"items"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxQuickLaunchPutBody))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&input) != nil || decoder.Decode(new(json.RawMessage)) != io.EOF {
		accountError(w, 400, "请求格式无效")
		return
	}
	if len(input.Items) > MaxQuickLaunchApps {
		accountError(w, 400, "最多添加 32 个快捷启动应用")
		return
	}

	b.mu.Lock()
	cached := b.appCatalogs[owner.User+"/"+deviceID]
	b.mu.Unlock()
	catalog := make(map[string]CatalogApp)
	var icons map[string][]byte
	if cached != nil && time.Since(cached.fetchedAt) < catalogIconKeepTTL {
		for _, app := range cached.apps {
			catalog[app.AppID] = app
		}
		icons = cached.icons
	}

	ids := make([]string, 0, len(input.Items))
	seen := make(map[string]bool, len(input.Items))
	for _, item := range input.Items {
		if !quickLaunchAppIDRule.MatchString(item.AppID) || seen[item.AppID] {
			accountError(w, 400, "应用信息无效")
			return
		}
		seen[item.AppID] = true
		ids = append(ids, item.AppID)
	}
	list, version, status := b.config.Accounts.updateQuickLaunch(owner.User, deviceID, input.Version, ids, catalog, icons)
	switch status {
	case http.StatusNotFound:
		accountError(w, status, "设备不存在")
	case http.StatusConflict:
		accountError(w, status, "快捷启动列表已更新，请重试")
	case http.StatusUnprocessableEntity:
		accountError(w, status, "应用目录已更新，请重新获取应用列表")
	case http.StatusOK:
		b.devicesChanged(owner.User)
		writeJSON(w, status, map[string]any{"items": list, "version": version})
	default:
		accountError(w, status, "无法保存快捷启动列表")
	}
}

func (s *AccountStore) updateQuickLaunch(user, deviceID string, version *string, ids []string, catalog map[string]CatalogApp, icons map[string][]byte) ([]QuickLaunchApp, string, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := os.Stat(filepath.Join(s.deviceFolder(user), deviceID+".json")); err != nil {
		return nil, "", http.StatusNotFound
	}
	if version != nil && *version != s.quickLaunchVersion(user, deviceID) {
		return nil, "", http.StatusConflict
	}
	existing, err := s.loadQuickLaunchLocked(user, deviceID)
	if err != nil {
		return nil, "", http.StatusServiceUnavailable
	}
	pinned := make(map[string]QuickLaunchApp, len(existing))
	for _, app := range existing {
		pinned[app.AppID] = app
	}
	list := make([]QuickLaunchApp, 0, len(ids))
	for _, id := range ids {
		if app, ok := pinned[id]; ok {
			list = append(list, app)
		} else if app, ok := catalog[id]; ok {
			list = append(list, QuickLaunchApp{AppID: id, Name: app.Name, IconHash: app.IconHash, AddedAt: time.Now().Unix()})
		} else {
			return nil, "", http.StatusUnprocessableEntity
		}
	}
	if err = s.saveQuickLaunchLocked(user, deviceID, list, icons); err != nil {
		return nil, "", http.StatusServiceUnavailable
	}
	return list, s.quickLaunchVersion(user, deviceID), http.StatusOK
}

func (b *broker) removeQuickLaunch(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	appID := r.PathValue("appId")
	if !b.config.Accounts.deviceExists(owner.User, deviceID) {
		accountError(w, 404, "设备不存在")
		return
	}
	if !quickLaunchAppIDRule.MatchString(appID) {
		accountError(w, 400, "应用 ID 无效")
		return
	}
	b.config.Accounts.mu.Lock()
	list, err := b.config.Accounts.loadQuickLaunchLocked(owner.User, deviceID)
	if err == nil {
		idx := slices.IndexFunc(list, func(a QuickLaunchApp) bool { return a.AppID == appID })
		if idx < 0 {
			b.config.Accounts.mu.Unlock()
			accountError(w, 404, "快捷启动应用不存在")
			return
		}
		list = slices.Delete(list, idx, idx+1)
		err = b.config.Accounts.saveQuickLaunchLocked(owner.User, deviceID, list, nil)
	}
	b.config.Accounts.mu.Unlock()
	if err != nil {
		accountError(w, 503, "无法移除快捷启动应用")
		return
	}
	b.devicesChanged(owner.User)
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) getQuickLaunchIcon(w http.ResponseWriter, r *http.Request) {
	owner, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	hash := r.PathValue("hash")
	if !deviceRule.MatchString(deviceID) || !quickLaunchIconHashRule.MatchString(hash) {
		http.NotFound(w, r)
		return
	}
	file, err := os.Open(b.config.Accounts.quickLaunchIconPath(owner.User, deviceID, hash))
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxQuickLaunchIconBytes {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "image/png")
	w.Header().Set("ETag", strconv.Quote(hash))
	http.ServeContent(w, r, hash+".png", info.ModTime(), file)
}
