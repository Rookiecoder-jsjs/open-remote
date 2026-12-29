// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, kReleaseMode, TargetPlatform, visibleForTesting;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'awdl_notice.dart';
import 'cover_cache.dart';
import 'file_transfer/file_transfer_window.dart';
import 'file_transfer/files_process.dart';
import 'utility_windows.dart';
import 'device_tool_runtime.dart';
import 'device_update_receiver.dart';
import 'host_name.dart';
import 'mock.dart';
import 'lan_directory.dart';
import 'network_path.dart';
import 'strings.dart';
import 'logging/app_logger.dart';
import 'logging/environment.dart' show denied, logSessionStart;
import 'pages/video_settings.dart' show VideoChoice;
import 'process_session_window.dart';
import 'release_updates.dart';
import 'second_display.dart';

part 'state/state_auth.dart';
part 'state/state_host.dart';
part 'state/state_lan.dart';
part 'state/state_terminal.dart';
part 'state/state_devices.dart';
part 'state/state_assist.dart';

/// Local pairings belong to this installation. The optional account uses [client].
/// [ORClientFailure.code] when signing in before a server is set.
const noServer = 'no_server';

enum HostTool { shutdown, restart, map, catalog }

/// One incoming request. Replies belong to this instance only.
class IncomingRequest {
  const IncomingRequest({
    required this.name,
    required this.platform,
    required this.control,
    this.files = false,
    this.local = false,
    this.terminalId,
    this.replacing = false,
    this.assist = false,
    this.verified = false,
    this.tool,
    this.port,
    this.requesterUser = '',
  });
  final String name;
  final String platform;
  final bool control;
  final bool files, local, replacing;
  final String? terminalId;
  final bool assist, verified;
  final HostTool? tool;
  final int? port;
  final String requesterUser;
}

/// A device currently viewing or controlling this one.
class IncomingSession {
  final bool local;
  IncomingSession({
    this.local = false,
    required this.name,
    required this.platform,
    required this.control,
    this.assist = false,
    this.requesterUser = '',
  }) : since = DateTime.now();
  final String name;
  final String platform;
  final bool control;
  final bool assist;
  final String requesterUser;
  final DateTime since;
}

class AppState extends ChangeNotifier {
  AppState({required this.appearance, OpenRemoteClient? client, ReleaseUpdates? updates})
    : client = client ?? OpenRemoteClient(),
      updates = updates ?? ReleaseUpdates() {
    this.updates.addListener(notifyListeners);
  }

  final ORAppearance appearance;
  final OpenRemoteClient client;
  final ReleaseUpdates updates;
  late final _remoteUpdater = DeviceUpdateReceiver(client, updates,
    automaticEnabled: () => _automaticHostUpdate,
    prepareToQuit: prepareToQuit,
    notice: (seconds) => _set(() => updateRestartIn = seconds),
  );
  static const _automaticHostUpdateKey = 'updates.allowSameAccountRestart';
  bool _automaticHostUpdate = false;
  int? updateRestartIn;
  ServerCompatibility? serverCompatibility;
  void Function(String)? reportDeviceToolError;
  late final deviceTools = DeviceToolsRuntime(
    client,
    approveDeviceTool,
    (error) => reportDeviceToolError?.call(error),
  );
  late final secondDisplay = SecondDisplay(client);
  static const _serverKey = 'connection.server';
  static const _sessionKey = 'connection.session';
  static const _deviceKey = 'device.id';
  // The retired host.requireApproval preference had a different scope.
  static const _approvalKey = 'host.confirmRemoteAccess';
  static const _privacyKey = 'host.privacyScreen';
  static const _lockKey = 'host.lockOnEnd';
  static const _preferRelayKey = 'network.preferRelay';
  static const _proxyModeKey = 'network.proxyMode';
  static const _proxyUrlKey = 'network.proxyUrl';
  static const _readNotificationsKey = 'notifications.readIds';

  /// Demo mode (mock devices and account, fake sign-in) when no server is
  /// set. Only for tests and design review (`--dart-define=OPENREMOTE_DEMO=true`);
  /// native builds without a server start with the local directory.
  static bool demoMode = const bool.fromEnvironment('OPENREMOTE_DEMO');

  /// Server used until the user picks one (`--dart-define=OPENREMOTE_SERVER=…`).
  static const defaultServer = String.fromEnvironment('OPENREMOTE_SERVER');

  bool _loggedIn = demoMode;
  bool _hostActive = false;
  bool get _controlled => _hostActive;
  set _controlled(bool active) {
    if (_hostActive == active) return;
    _hostActive = active;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      const MethodChannel('openremote_native/remote')
          .invokeMethod<void>('hostSessionActive', active)
          .ignore();
    }
  }
  bool _hostRecovering = false;
  bool get hostRecovering => _controlled && _hostRecovering;
  bool _controlledExpanded = true;
  bool _updateAvailable = demoMode;
  bool _showAddBanner = true;
  String? _controllingId;
  DateTime _controllingSince = DateTime.now();
  String _server = '';
  List<MockDevice> _remoteDevices = const [];
  List<ServerNotification> _notifications = const [];
  Set<String> _readNotificationIds = {};
  int _notificationsReadSeq = 0;
  AccountInfo? _account;
  late final _covers = DeviceCovers(CoverCache(), client.wallpaper, _notify);
  late final _wallpaperUpload = AccountWallpaperUpload(
    OpenRemoteNative.wallpaperStamp,
    OpenRemoteNative.wallpaper,
    client.uploadWallpaper,
  );
  ORClientFailure? _deviceSyncFailure;
  Timer? _poll;
  // 30-second ticks between full reads while the server pushes changes.
  static const _fullPollTicks = 20;
  int _ticksToFullPoll = _fullPollTicks;
  bool _pushOnline = false;
  bool _notificationsFailed = false;
  @visibleForTesting
  set pushOnline(bool value) => _pushOnline = value;
  StreamSubscription<bool>? _pathSubscription;
  Timer? _directoryRetry;
  Timer? _directoryGrace;
  bool get refreshingDirectory => _directoryGrace != null;
  DateTime _controlledSince = DateTime.now();
  int _deviceRefreshSequence = 0;
  int _lastAppliedDeviceRefresh = 0;
  Future<List<QuickLaunchApp>>? _appScan;
  final Map<String, QuickLaunchList> _demoQuickLaunch = {};
  final Map<String, DateTime> _sessionSince = {};

  // Remote assistance & favorite devices.
  AssistSettings? _assistSettings;
  bool _assistLoading = false;
  int _assistRead = 0;
  String? _assistError;
  List<FavoriteDevice> _favorites = const [];
  bool _favoritesLoading = false;
  int _favoritesRead = 0;
  String? _favoritesError;
  bool _disposed = false;

  AssistSettings _demoAssist = const AssistSettings(
    deviceId: 'mac-studio',
    assistId: '472033235',
    enabled: false,
    verifyMode: AssistSettings.verifyTempOnly,
    refreshPolicy: AssistSettings.refreshAfterSession,
    tempCode: 'C9YLFEBZ',
    tempCodeAt: 0,
    hasFixedPassword: false,
  );
  final List<FavoriteDevice> _demoFavorites = [
    const FavoriteDevice(
      assistId: '815294061',
      alias: '产品部设计机',
      name: 'WIN-DESIGN-01',
      platform: 'windows',
      online: true,
      busy: false,
      acceptsAssist: true,
      hasSavedCode: true,
    ),
    const FavoriteDevice(
      assistId: '309481726',
      alias: '妈妈的电脑',
      name: 'MacBook-Air',
      platform: 'macos',
      online: false,
      busy: false,
      acceptsAssist: false,
      hasSavedCode: false,
    ),
  ];

  // Incoming sessions (desktop host).
  bool _servingLanTool = false;
  late final lan = LanDirectory(_notify);
  ORRemoteHost? _lanHost, _receivingHost;
  Completer<void>? _lanHostReleased;
  ({String ref, String id, IncomingRequest request, Completer<String> decision})? _handoff;
  ({String id, IncomingRequest request, Completer<String> decision})? _accountTakeover;
  ({String id, String mode, DateTime until})? _takeoverGrant;
  final _lanWorkers = <String, FilesProcess>{};
  final _startingLan = <String>{};
  IncomingRequest? _lanFilesRequest;
  ORRemoteHost? _host;
  String? _hostRequestId;
  bool _quitting = false;
  Future<void>? _signInWrite;
  bool _hostWanted = false;
  bool _hostOnline = false;
  bool _hostCacheBounded = false;
  int _hostFailures = 0;
  Timer? _hostRetry;
  IncomingRequest? _request;
  IncomingRequest? _requestFrom; // who the current session is with
  IncomingSession? _incoming;
  AWDLNotice _incomingAWDLNotice = AWDLNotice();
  String? _hostProblem;
  int _terminalEpoch = 0;
  Timer? _terminalRetry;
  int _terminalFailures = 0;
  FilesProcess? _terminalHost;
  final _terminalRequests = <String, ({IncomingRequest request, Completer<bool> answer})>{};
  final _terminalPeers = <String, String>{};
  FilesProcess? _filesHost;
  Timer? _filesRetry;
  int _filesEpoch = 0;
  int _filesFailures = 0;
  IncomingRequest? _filesRequest;

  IncomingRequest? get incomingFilesRequest =>
      _filesRequest ?? _lanFilesRequest;

  ({IncomingRequest request, String? lanId, Completer<bool> decision})? _toolRequest;
  IncomingRequest? get incomingTool => _toolRequest?.request;
  IncomingRequest? get pendingRequest =>
      incomingRequest ?? incomingFilesRequest ?? incomingTerminal ?? incomingTool;

  bool _requireApproval = false;
  Future<bool>? _approvalWrite;
  bool? _failedApprovalValue;
  bool get requireApproval => _requireApproval;
  bool get savingApproval => _approvalWrite != null;
  bool? get failedApprovalValue => _failedApprovalValue;

  void _applyApproval(bool value) {
    _requireApproval = value;
    lan.requireApproval = value;
  }

  Future<bool> _saveApproval(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setBool(_approvalKey, value);
    } catch (_) {
      return false;
    }
  }

  Future<void> setRequireApproval(bool value) async {
    if (_disposed || _quitting || savingApproval) return;
    final write = _saveApproval(value);
    _set(() {
      _approvalWrite = write;
      _failedApprovalValue = null;
      // Apply a stricter policy immediately. Relax it only after a successful write.
      if (value) _applyApproval(true);
    });
    final saved = await write;
    _set(() {
      _approvalWrite = null;
      if (saved) {
        _applyApproval(value);
      } else {
        _failedApprovalValue = value;
        _applyApproval(true);
      }
    });
  }

  bool _hostPrivacy = false;
  bool _hostLockOnEnd = false;
  bool _preferRelay = false;
  String _proxyMode = 'none';
  String _proxyUrl = '';

  bool get preferRelay => _preferRelay;
  set preferRelay(bool v) {
    _set(() => _preferRelay = v);
    SharedPreferences.getInstance().then(
      (p) => p.setBool(_preferRelayKey, v),
      onError: (Object _) => false,
    );
  }

  String get proxyMode => _proxyMode;
  String get proxyUrl => _proxyUrl;

  void setProxy(String mode, [String url = '']) {
    final normalizedMode = mode == 'system' || mode == 'custom' ? mode : 'none';
    final normalizedUrl = normalizedMode == 'custom'
        ? (OpenRemoteClient.normalizeProxyAddress(url) ?? '')
        : '';
    final effectiveMode =
        normalizedMode == 'custom' && normalizedUrl.isEmpty ? 'none' : normalizedMode;
    _set(() {
      _proxyMode = effectiveMode;
      _proxyUrl = normalizedUrl;
    });
    client.configureProxy(mode: effectiveMode, url: normalizedUrl);
    SharedPreferences.getInstance().then((p) async {
      await p.setString(_proxyModeKey, effectiveMode);
      await p.setString(_proxyUrlKey, normalizedUrl);
    }, onError: (Object _) {});
  }

  /// 被控时启用防窥模式: every incoming session starts with this device's
  /// screen hidden and its keyboard and mouse locked (the viewer can turn
  /// it off). Applies from the next session.
  bool get hostPrivacy => _hostPrivacy;
  set hostPrivacy(bool v) {
    _set(() => _hostPrivacy = v);
    SharedPreferences.getInstance().then(
      (p) => p.setBool(_privacyKey, v),
      onError: (Object _) => false,
    );
  }

  /// 远控结束后自动锁屏 (the viewer can change it during a session).
  bool get hostLockOnEnd => _hostLockOnEnd;
  set hostLockOnEnd(bool v) {
    _set(() => _hostLockOnEnd = v);
    SharedPreferences.getInstance().then(
      (p) => p.setBool(_lockKey, v),
      onError: (Object _) => false,
    );
  }

  /// A request waiting for the user's answer.
  IncomingRequest? get incomingRequest => _request ?? _handoff?.request ?? _accountTakeover?.request;

  /// The device viewing or controlling this one.
  IncomingSession? get incoming => _incoming;
  AWDLNotice get incomingAWDLNotice => _incomingAWDLNotice;

  /// Devices viewing or controlling this one (two sample ones in the demo).
  int get controllerCount =>
      connected || supportsLan ? (_incoming == null ? 0 : 1) : 2;

  /// `permission-screen` / `permission-input` after a request could not be
  /// granted fully; cleared by [clearHostProblem].
  String? get hostProblem => _hostProblem;
  void clearHostProblem() => _set(() => _hostProblem = null);

  bool get loggedIn => connected ? client.signedIn : demoMode && _loggedIn;

  /// True when a server is configured.
  bool get connected => client.server != null;

  /// Signed-in account email ("demo@example.com" in the demo).
  String get userName =>
      connected ? (client.user ?? '') : (demoMode ? 'demo@example.com' : '');

  /// Bound devices out of the account limit, e.g. "4 / 64" (demo: 6 / 10).
  (int, int)? get deviceUsage => connected
      ? (_account == null ? null : (_account!.devices, _account!.deviceLimit))
      : (demoMode ? (6, 10) : null);

  /// A device's wallpaper thumbnail from the server, once downloaded.
  Uint8List? wallpaperOf(MockDevice device) =>
      _covers.images[device.id] ?? lan.paired[device.id]?.wallpaper;
  bool expectsWallpaper(MockDevice device) => _covers.expects(device.id);

  /// Devices on the account (mock devices in the demo).
  List<MockDevice> get devices =>
      supportsLan ? lan.merge(loggedIn?_remoteDevices:const [],client.device?.id) : connected ? _remoteDevices : (demoMode ? mockDevices : const []);

  /// Server-wide notifications pushed by administrators.
  List<ServerNotification> get notifications =>
      connected ? _notifications : const [];

  int get unreadNotificationCount =>
      notifications.where((n) => !_readNotificationIds.contains(n.id)).length;

  Set<String> get readNotificationIds => Set.unmodifiable(_readNotificationIds);

  /// Other devices that can host an incoming remote desktop session.
  Iterable<MockDevice> get remoteControlDevices =>
      devices.where((d) => !d.isThis && d.supportsRemoteControl);

  /// Last device-list error, shown on the device page.
  ORClientFailure? get deviceSyncFailure => _deviceSyncFailure;

  /// Remote assistance configuration for this device (desktop hosts only when connected).
  AssistSettings? get assistSettings => connected
      ? _assistSettings
      : (demoMode && _loggedIn ? _demoAssist : null);
  bool get assistLoading => _assistLoading;
  String? get assistError => _assistError;
  bool get canHostAssist => ORRemote.supported;

  /// Partner devices bookmarked on this account.
  List<FavoriteDevice> get favorites => connected
      ? _favorites
      : (demoMode && _loggedIn ? List.unmodifiable(_demoFavorites) : const []);
  bool get favoritesLoading => _favoritesLoading;
  String? get favoritesError => _favoritesError;
  bool get controlled => _controlled;

  /// Desktop: the "being controlled" panel fills the main window until the
  /// user collapses it to the sidebar card.
  bool get controlledExpanded => _controlled && _controlledExpanded;
  set controlledExpanded(bool v) => _set(() => _controlledExpanded = v);
  bool get updateAvailable => demoMode ? _updateAvailable : updates.release != null;
  bool get showAddBanner => _showAddBanner;

  /// Device this one is currently controlling, if any.
  String? get controllingId => _controllingId;
  DateTime get controlledSince => _controlledSince;

  set loggedIn(bool v) {
    if (connected) {
      if (!v) unawaited(signOut());
      return;
    }
    _set(() => _loggedIn = v);
  }

  set updateAvailable(bool v) => _set(() => _updateAvailable = v);
  set controlled(bool v) => _set(() {
    _controlled = v;
    if (v) {
      _controlledSince = DateTime.now();
      _controlledExpanded = true;
    }
  });

  set controllingId(String? v) => _set(() {
    if (v != null && v != _controllingId) _controllingSince = DateTime.now();
    _controllingId = v;
  });

  /// When this device started controlling [controllingId].
  DateTime get controllingSince => _controllingSince;

  /// Optional server address used for sign-in. Empty keeps native clients local.
  String get server => _server;

  /// Web builds served by the signal server (`--dart-define=OPENREMOTE_SAME_ORIGIN=true`)
  /// always talk to the server they were loaded from.
  static const _sameOrigin = bool.fromEnvironment('OPENREMOTE_SAME_ORIGIN');

  /// True when the server address is fixed to the page's origin.
  bool get serverLocked => kIsWeb && _sameOrigin;

  String? _renamedDeviceName;

  String _effectiveDeviceName(String fallback) =>
      _renamedDeviceName ?? fallback;

  /// Restores this installation's ID, the saved server and, when still
  /// valid, the saved sign-in.
  Future<void> restore() async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      // No platform storage (tests, some web contexts).
    }
    var id = prefs?.getString(_deviceKey);
    if (id == null || !RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      final r = Random.secure();
      id = List.generate(
        16,
        (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      try {
        await prefs?.setString(_deviceKey, id);
      } catch (_) {}
    }
    client.device = LocalDevice(
      id: id,
      name: localDeviceName(),
      platform: localPlatform(),
    );
    final approval = prefs?.get(_approvalKey);
    if (prefs == null || (approval != null && approval is! bool)) {
      _failedApprovalValue = true;
      _applyApproval(true);
    } else {
      _applyApproval(approval == true);
    }
    _hostPrivacy = prefs?.getBool(_privacyKey) ?? false;
    _hostLockOnEnd = prefs?.getBool(_lockKey) ?? false;
    _preferRelay = prefs?.getBool(_preferRelayKey) ?? false;
    _proxyMode = prefs?.getString(_proxyModeKey) ?? 'none';
    _proxyUrl = prefs?.getString(_proxyUrlKey) ?? '';
    client.configureProxy(mode: _proxyMode, url: _proxyUrl);
    _readNotificationIds =
        (prefs?.getStringList(_readNotificationsKey) ?? const <String>[]).toSet();
    _automaticHostUpdate = prefs?.getBool(_automaticHostUpdateKey) ?? false;

    if (prefs != null) _startLan(prefs);
    final raw = prefs?.getString(_sessionKey);
    StoredSession? saved;
    if (raw != null) {
      try {
        saved = StoredSession.fromJson(jsonDecode(raw));
      } catch (_) {}
    }
    // A stored empty address always wins. Some 0.2.5 installs used the
    // build-time suggestion and saved only the signed-in session. When the
    // new build has no suggestion, recover the origin of a valid session.
    final savedServer = prefs?.getString(_serverKey);
    final recoverOrigin =
        !kIsWeb && savedServer == null && defaultServer.isEmpty && saved != null;
    final server = serverLocked
        ? Uri.base.origin
        : savedServer ?? (recoverOrigin ? saved.server : defaultServer);
    if (server.isEmpty) return;
    try {
      await setServer(server, save: false);
    } on ORClientFailure {
      return;
    }
    if (raw == null) return;
    final snapshot = saved == null ? null : await _covers.cache.read(saved);
    if (_disposed || client.signedIn) return;
    if (saved != null && client.restoreSession(saved)) {
      if (snapshot != null) {
        _covers.restore(snapshot);
        _remoteDevices = [
          for (final d in snapshot.devices)
            MockDevice.fromRemote(d, thisId: client.device?.id),
        ];
      }
      if (recoverOrigin) {
        prefs?.setString(_serverKey, server).ignore();
      }
      signedIn();
    } else {
      if (recoverOrigin) {
        client.clearServer();
        _set(() => _server = '');
      }
      await _saveSession();
    }
  }

  /// Keeps the stored sign-in in step with [client]; cleared when signed out.
  Future<void> _saveSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final session = client.session;
      if (session == null) {
        await prefs.remove(_sessionKey);
      } else {
        await prefs.setString(_sessionKey, jsonEncode(session.toJson()));
      }
    } catch (_) {}
  }

  /// Validates and switches server. A blank address removes it. Throws
  /// [ORClientFailure] for an invalid address.
  Future<void> setServer(String address, {bool save = true}) async {
    final v = address.trim();
    if (v.isEmpty) {
      await signOut();
      client.clearServer();
      _set(() {
        _server = '';
        serverCompatibility = null;
      });
    } else {
      final origin = OpenRemoteClient.normalizeServer(v);
      if (origin.toString() == client.server?.toString()) return;
      if (save && client.signedIn) {
        // Revoke on the old origin before replacing it. Native LAN sessions
        // have their own credentials and stay open through signOut().
        await signOut();
      } else {
        deviceTools.stop();
        _stopHost();
        _stopPolling();
        _covers.reset();
        if (save) unawaited(_covers.cache.clear());
      }
      client.setServer(origin.toString());
      // A different server ends the stored sign-in (restore() passes
      // save: false and reads the session afterwards).
      if (save) unawaited(_saveSession());
      _set(() {
        _server = origin.toString();
        serverCompatibility = null;
        _remoteDevices = const [];
        _notifications = const [];
        _account = null;
        _deviceSyncFailure = null;
        _clearAssistState();
      });
    }
    if (!save) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_serverKey, _server);
    } catch (_) {}
  }

  Future<void> _readServerCompatibility(Uri origin) async {
    try {
      final value = await client.compatibility();
      if (!_disposed && client.server == origin && value != null) {
        _set(() => serverCompatibility = value);
      }
    } on ORClientFailure {
      // Older and temporarily unreachable servers can still be configured.
    }
  }

  Future<DeviceSoftware?> _softwareReport() async {
    try {
      final build = await updates.readInstalledBuild().timeout(const Duration(seconds: 2));
      final canUpdate = kReleaseMode && updates.supportsRemoteInstall;
      return DeviceSoftware(
        version: build.version, build: build.buildNumber, protocol: controlProtocolVersion,
        canUpdate: canUpdate, autoUpdate: canUpdate && _automaticHostUpdate,
        updateFailed: canUpdate && updates.previousInstallFailed,
      );
    } catch (_) {
      return null;
    }
  }

  /// Disconnect this process while keeping the saved account session.
  Future<void> prepareToQuit() async {
    if (_quitting) return;
    _quitting = true;
    unawaited(closeUtilityWindows());
    await secondDisplay.disconnect();
    _stopConnections();
    await _approvalWrite;
    await _signInWrite;
  }

  void _stopConnections() {
    lan.dispose();
    _stopLanWorkers();
    deviceTools.stop();
    _stopHost();
    _stopPolling();
    client.close();
  }

  @override
  void dispose() {
    _controlled = false;
    _covers.reset();
    _disposed = true;
    updates.dispose();
    if (!_quitting) _stopConnections();
    secondDisplay.dispose();
    super.dispose();
  }

  void dismissAddBanner() => _set(() => _showAddBanner = false);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _set(VoidCallback f) {
    if (_disposed) return;
    f();
    notifyListeners();
  }
}

class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
    : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
