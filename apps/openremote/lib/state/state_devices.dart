// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../state.dart';

/// Account device list, wallpapers, quick-launch apps, and takeover actions.
extension AppStateDevices on AppState {
  Future<List<QuickLaunchApp>> _scanInstalledApps() async {
    try {
      return (await OpenRemoteNative.listInstalledApps())
          .map(QuickLaunchApp.fromNative).nonNulls.toList();
    } finally {
      _appScan = null;
    }
  }

  Future<QuickLaunchList> quickLaunchApps(MockDevice device, {bool refresh = false}) async {
    if (localServices(device.id)) {
      return QuickLaunchList('', lan.paired[device.id]!.apps);
    }
    if (connected) {
      return client.quickLaunchApps(device.id, version: refresh ? null : device.remote?.quickLaunchVersion ?? '');
    }
    final catalog = _demoCatalog(device);
    return _demoQuickLaunch[device.id] ?? QuickLaunchList('', [catalog.first]);
  }

  Future<List<QuickLaunchApp>> appCatalog(MockDevice device, {bool refresh = false}) async =>
      localServices(device.id)
      ? lan.catalog(device.id)
      : connected
      ? client.appCatalog(device.id, refresh: refresh)
      : _demoCatalog(device);

  Future<QuickLaunchList> saveQuickLaunchApps(
    MockDevice device, String version, List<QuickLaunchApp> items,
  ) async {
    if (localServices(device.id)) return lan.pinApps(device.id, items);
    if (connected) {
      return client.saveQuickLaunchApps(device.id, version, items);
    }
    return _demoQuickLaunch[device.id] = QuickLaunchList(version, List.unmodifiable(items));
  }

  List<QuickLaunchApp> _demoCatalog(MockDevice device) =>
      device.platform == ORDevicePlatform.windows
      ? const [
          QuickLaunchApp('win:0000000000000001', 'Microsoft Edge'),
          QuickLaunchApp('win:0000000000000002', 'FanControl'),
          QuickLaunchApp('win:0000000000000003', 'Visual Studio Code'),
        ]
      : const [
          QuickLaunchApp('mac:0000000000000001', 'Safari'),
          QuickLaunchApp('mac:0000000000000002', 'Preview'),
          QuickLaunchApp('mac:0000000000000003', 'Calendar'),
        ];

  /// Since when [device] has been in a session with another device (as
  /// first seen here).
  DateTime sessionSince(MockDevice device) =>
      _sessionSince[device.id] ?? DateTime.now();

  /// Register intent before opening the new desktop session. A protected
  /// host stays busy until it approves that join.
  Future<void> takeOver(MockDevice device) async {
    if (!connected) return;
    if (localSession(device) || sessionUnavailable(device)) {
      throw const ORClientFailure('lan_busy');
    }
    await client.takeOver(device.id);
    await refreshDevices();
  }

  /// Whether [device] is in a session with this device (as the server
  /// reports; in the demo, an open session window).
  bool controlling(MockDevice device) => useLan(device.id)
      ? _controllingId == device.id
      : connected
      ? device.inSession && device.remote?.controllerId == client.device?.id
      : _controllingId == device.id;

  /// Ends the session [device] is serving, whoever controls it.
  Future<void> disconnectDevice(MockDevice device) async {
    if (!connected || lanOnly(device.id) || useLan(device.id) ||
        localSession(device) || sessionUnavailable(device)) {
      if (_controllingId == device.id) controllingId = null;
      return;
    }
    await client.disconnect(device.id);
    await refreshDevices();
  }

  /// Renames a device on the account. Throws [ORClientFailure] with the
  /// server's message. The demo has nothing to rename.
  Future<void> renameDevice(MockDevice device, String name) async {
    if (lanOnly(device.id)) {
      lan.rename(device.id, name);
      return;
    }
    if (!connected) return;
    await client.renameDevice(device.id, name);
    await refreshDevices();
  }

  /// Deletes a device from the account, which also ends its sign-in.
  /// Deleting this device signs out here. Throws [ORClientFailure].
  Future<void> removeDevice(MockDevice device) async {
    if (lanOnly(device.id)) {
      forgetLan(device.id);
      return;
    }
    if (!connected) return;
    await client.removeDevice(device.id);
    if (device.isThis) {
      await signOut();
    } else {
      await refreshDevices();
    }
  }

  void _invalidateDirectory() {
    _lastAppliedDeviceRefresh = ++_deviceRefreshSequence;
    // Invalidate old responses immediately without claiming an outage on
    // every route change. Repeated failures must not extend this grace.
    if (_deviceSyncFailure == null) {
      _directoryGrace ??= Timer(const Duration(seconds: 5), () {
        _directoryGrace = null;
        if (_disposed || _quitting || !connected) return;
        _set(() {
          // Keep names visible after a prolonged outage, but expire every
          // capability and busy badge until a fresh response arrives.
          _remoteDevices = [
            for (final d in _remoteDevices)
              MockDevice(
                id: d.id, name: d.name, platform: d.platform, os: d.os,
                presence: ORPresence.offline, seed: d.seed, isThis: d.isThis,
              ),
          ];
          _deviceSyncFailure = const ORClientFailure(ORClientFailure.network);
        });
      });
    }
    // Keep the last successful snapshot during the bounded refresh window.
    // Sign-out and account changes still clear it.
    _notify();
    _scheduleDirectoryRetry();
  }

  void _scheduleDirectoryRetry() {
    _directoryRetry?.cancel();
    _directoryRetry = Timer(refreshingDirectory ? const Duration(milliseconds: 750) : const Duration(seconds: 3), () {
      if (!_disposed && !_quitting && connected) unawaited(refreshDevices());
    });
  }

  void _stopPolling() {
    _pushOnline = false;
    _notificationsFailed = false;
    _ticksToFullPoll = AppState._fullPollTicks;
    _wallpaperUpload.online = false;
    unawaited(_pathSubscription?.cancel());
    _pathSubscription = null;
    _directoryRetry?.cancel();
    _directoryGrace?.cancel();
    _directoryGrace = null;
    _poll?.cancel();
    _poll = null;
  }

  Future<void> refreshNotifications() async {
    final session = client.session;
    if (!connected || session == null) return;
    final seq = ++_notificationsReadSeq;
    try {
      final list = await client.notifications();
      final current = client.session;
      if (_disposed ||
          seq != _notificationsReadSeq ||
          current?.server != session.server ||
          current?.token != session.token) {
        return;
      }
      _notificationsFailed = false;
      _set(() => _notifications = list);
    } on ORClientFailure {
      if (seq == _notificationsReadSeq) _notificationsFailed = true;
      // Older servers without /api/account/notifications or transient errors.
    }
  }

  void markNotificationRead(String id) {
    if (id.isEmpty || _readNotificationIds.contains(id)) return;
    final merged = {..._readNotificationIds, id};
    final trimmed = merged.length > 100
        ? merged.skip(merged.length - 100).toSet()
        : merged;
    _set(() => _readNotificationIds = trimmed);
    SharedPreferences.getInstance().then(
      (p) => p.setStringList(AppState._readNotificationsKey, trimmed.toList()),
      onError: (Object _) => false,
    );
  }

  void markNotificationsRead() {
    if (_notifications.isEmpty) return;
    final ids = _notifications.map((n) => n.id).toSet();
    final merged = {..._readNotificationIds, ...ids};
    if (merged.length == _readNotificationIds.length) return;
    // Cap stored IDs to avoid unbounded SharedPreferences growth.
    final trimmed = merged.length > 100
        ? merged.skip(merged.length - 100).toSet()
        : merged;
    _set(() => _readNotificationIds = trimmed);
    SharedPreferences.getInstance().then(
      (p) => p.setStringList(AppState._readNotificationsKey, trimmed.toList()),
      onError: (Object _) => false,
    );
  }

  Future<void> refreshDevices() async {
    final session = client.session;
    if (session == null) return;
    final sequence = ++_deviceRefreshSequence;

    // A pull to refresh can finish ahead of an earlier presence or poll update.
    bool acceptResult() {
      final current = client.session;
      if (_disposed ||
          sequence < _lastAppliedDeviceRefresh ||
          current?.server != session.server ||
          current?.token != session.token) {
        return false;
      }
      _lastAppliedDeviceRefresh = sequence;
      return true;
    }

    try {
      final list = await client.devices();
      AccountInfo? account;
      try {
        account = await client.account();
      } on ORClientFailure {
        // Older servers have no /api/account: keep the device list anyway.
      }
      if (!acceptResult()) return;
      final devices = [
        for (final d in list)
          MockDevice.fromRemote(d, thisId: client.device?.id),
      ];
      final local = client.device;
      if (local != null) {
        for (final d in list) {
          if (d.id == local.id && d.renamed && d.name.isNotEmpty) {
            // Preserve the user-renamed device name from the account without
            // mutating client.device identity while presence startup is in flight.
            _renamedDeviceName = d.name;
            break;
          }
        }
      }
      final now = DateTime.now();
      _sessionSince.removeWhere(
        (id, _) => !devices.any((d) => d.id == id && d.inSession),
      );
      for (final d in devices) {
        if (d.inSession) _sessionSince.putIfAbsent(d.id, () => now);
      }
      _directoryRetry?.cancel();
      _directoryGrace?.cancel();
      _directoryGrace = null;
      _covers.refresh(session, list);
      _set(() {
        _remoteDevices = devices;
        _account = account;
        _deviceSyncFailure = null;
      });
      // Reuse the directory poll so a missing policy never starts a file read.
      unawaited(_wallpaperUpload.refresh(
        enabled: account?.wallpaperUploadEnabled == true,
        current: () {
          final active = client.session;
          return !_disposed && !_quitting &&
              active?.server == session.server && active?.token == session.token;
        },
      ));
    } on ORClientFailure catch (e) {
      // A failure from an earlier path must not invalidate a newer request.
      if (e.code == ORClientFailure.network && sequence < _deviceRefreshSequence) return;
      if (e.code == ORClientFailure.superseded || !acceptResult()) return;
      if (e.code == ORClientFailure.notAuthenticated) {
        await signOut();
        return;
      }
      if (e.code == ORClientFailure.network) {
        _invalidateDirectory();
        return;
      }
      _directoryGrace?.cancel();
      _directoryGrace = null;
      _set(() => _deviceSyncFailure = e);
    }
  }
}
