// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueListenable, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../awdl_notice.dart';
import '../ctl/session_control.dart';
import '../keyboard.dart';
import '../remote_keys.dart';
import '../logging/app_logger.dart';
import '../logging/session_data.dart' show codecSettings;
import '../strings.dart';
import '../native_touch.dart';
import 'session/actual_size_scrollbars.dart';
import 'session/color_diagnostics.dart';
import 'session/color_support_dialog.dart';
import 'session/network_overlay.dart';
import 'session/pointer_lock_session.dart';
import 'session/remote_models.dart';
import 'session/remote_stats_tracker.dart';
import 'session/session_hint.dart';
import 'session/session_protocol.dart';
import 'session/app_launcher.dart';
import 'session/assist_code_prompt.dart';
import 'session/session_security.dart';
import 'session/session_displays.dart';
import 'session/session_multiscreen.dart';
import 'session/main_video_path.dart';
import 'session/session_windows.dart';
import 'session/session_clipboard.dart';
import 'session/session_unlock.dart';
import 'session/reconnect.dart';
import 'session/stream_stall_monitor.dart';
import 'session/windows_hdr_viewport.dart';
import 'session/stats_contrast.dart';
import 'video_settings.dart';

export 'session/remote_models.dart';

part 'remote_screen_input.dart';

/// The remote device's screen, streamed by the native viewer, and our mouse
/// and keyboard sent back. Fills its box with the picture letterboxed.
class RemoteScreen extends StatefulWidget {
  const RemoteScreen({
    super.key,
    required this.target,
    required this.onPhase,
    this.streamStalls,
    this.onMicrophoneEvent,
    this.onAssistCodeError,
    this.launcher,
    this.muted = false,
    this.smooth = true,
    this.preferredBitrate,
    this.preferredLimit,
    this.preferredFps,
    this.localCursor = true,
    this.onLocalCursorChanged,
    this.nativeTouch = false,
    this.onNativeTouchChanged,
    this.onHostNativeTouchChanged,
    this.pointerLockBlocked = false,
    this.actualSize = false,
    this.reconnecting = false,
    this.stats,
    this.security,
    this.unlock,
    this.displays,
    this.multiScreen,
    this.remoteWindows,
    this.keyboard,
    this.sendShortcuts = false,
    this.onLocalShortcut,
    this.onHookUnavailable,
    this.hideWindowsHdr = false,
    this.windowsHdrExclusions = const [],
  });

  /// 设置 › 键盘: this side's shortcuts, the key maps and the exceptions.
  final KeyboardSettings? keyboard;

  /// 发送系统快捷键到被控端 for this session: while the remote picture has
  /// keyboard focus, a native hook sends system shortcuts to the remote.
  final bool sendShortcuts;

  /// One of this side's shortcuts was pressed (never sent).
  final ValueChanged<LocalShortcut>? onLocalShortcut;

  /// The hook could not start: 'permission' (macOS Accessibility is off).
  final ValueChanged<String>? onHookUnavailable;

  /// The host's privacy screen, lock and sound: filled from its
  /// session-state, and changes made in the UI are sent to it.
  final SessionSecurity? security;
  final SessionUnlock? unlock;
  final SessionDisplays? displays;
  final SessionMultiScreen? multiScreen;
  final SessionWindows? remoteWindows;

  /// Filled with the session's live numbers and settings.
  final ValueNotifier<RemoteStats>? stats;

  /// Replaces a session that just ended (switching 观看/控制模式): the
  /// remote needs a moment to free up and listen again, so retry while it
  /// reports busy or not listening.
  final bool reconnecting;
  final RemoteTarget target;
  final SessionAppLauncher? launcher;

  /// 主控端鼠标: our own cursor over the picture, and the remote leaves its
  /// cursor out. Otherwise (被控端鼠标) the remote cursor is in the picture
  /// and our pointer locks into the viewport to send relative deltas.
  final bool localCursor;
  final ValueChanged<bool>? onLocalCursorChanged;

  /// Windows-to-Windows native multi-touch: forward raw `PointerDeviceKind.touch`
  /// contacts (up to 10 simultaneous fingers) directly to the Windows host while
  /// leaving mouse input unaffected.
  final bool nativeTouch;
  final ValueChanged<bool>? onNativeTouchChanged;
  final ValueChanged<bool>? onHostNativeTouchChanged;

  /// True while a menu, cover, or blocking overlay sits over the picture so
  /// pointer lock must be released and cannot be acquired.
  final bool pointerLockBlocked;

  /// One decoded pixel per local physical pixel. Use the scrollbars to pan.
  final bool actualSize;
  final bool hideWindowsHdr;
  final List<GlobalKey> windowsHdrExclusions;

  /// Progress; [message] is the server's or helper's reason on failure.
  final void Function(RemotePhase phase, String? message) onPhase;
  final StreamStallMonitor? streamStalls;
  final ValueChanged<Map<String, Object?>>? onMicrophoneEvent;
  final ValueChanged<String>? onAssistCodeError;
  final bool muted;

  /// Smooth playback: every decoded frame in order (see ORRemoteViewer.setSmooth).
  final bool smooth;

  /// Null follows the host's initial setting. Zero selects automatic bitrate.
  final int? preferredBitrate;
  final Size? preferredLimit;
  final int? preferredFps;

  @override
  State<RemoteScreen> createState() => RemoteScreenState();
}

class RemoteScreenState extends State<RemoteScreen>
    with WidgetsBindingObserver
    implements CtlScreen, CtlDesktopMouse, CtlDesktopTouch {
  @override
  bool get ctlLocalCursor => widget.localCursor;
  @override
  bool get ctlPointerLocked => _pointerLock.locked;
  @override
  void setCtlLocalCursor(bool local) => widget.onLocalCursorChanged?.call(local);
  @override
  bool get ctlHostNativeTouch => _hostNativeTouch;
  @override
  bool get ctlNativeTouch => widget.nativeTouch;
  @override
  int get ctlActiveTouchCount => _nativeTouch.activeCount;
  @override
  void setCtlNativeTouch(bool enabled) => widget.onNativeTouchChanged?.call(enabled);
  @override
  Future<bool> setCtlPointerLocked(bool locked) async {
    if (!locked) {
      _pointerLock.unlock(reason: PointerLockReason.manual);
      return false;
    }
    if (!_canLockPointer) return false;
    _initialFocusDone = true;
    if (!_focus.hasFocus) _focus.requestFocus();
    return _acquirePointerLock();
  }
  @override
  ValueListenable<RemoteStats>? get ctlStats => widget.stats;
  @override
  // The host may have granted only viewing for a control request.
  String get ctlMode =>
      _phase == RemotePhase.streaming && widget.target.mode == 'control' && !_control
          ? 'view'
          : widget.target.mode;
  final _awdlNotice = AWDLNotice(viewer: true);
  final _systemAudioNotice = SystemAudioNotice();
  ORRemoteViewer? _viewer;
  StreamSubscription<Map<String, Object?>>? _events;
  Size? _video;
  bool _showHDR = false;
  bool _nativeVideoUnavailable = false;
  bool _colorChange = false;
  String? _colorChangeCodec;
  String? _lastRequestedCodec;
  bool _restoreBitratePending = false;
  StreamFormat? _requestedStreamFormat;
  String? _preferredFormatId;
  int? _initialHostFps;
  Timer? _formatRetry;
  int _formatRetries = 0;
  bool _control = false;
  bool _hostNativeTouch = false;
  late final NativeTouchController _nativeTouch = NativeTouchController(
    onSend: (payload) => _viewer?.input(payload),
  );
  SessionClipboard? _clipboard;
  Timer? _clipboardNoticeTimer;
  bool _clipboardNotice = false;
  final _clipboardOverlay = GlobalKey();
  final _clipboardKeys = <String>{};
  late final PointerLockSession _pointerLock = PointerLockSession(
    onStateChanged: () {
      if (mounted) setState(() {});
    },
    onMoveRelative: (dx, dy) {
      if (_canUsePointer) _viewer?.moveRelative(dx, dy);
    },
    onTransition: _onPointerLockTransition,
  );
  Timer? _pointerLockNoticeTimer;
  PointerLockNotice? _pointerLockNotice;
  final _pointerLockOverlay = GlobalKey();
  bool _routeCurrent = true;
  int _buttons = 0;
  Offset _last = Offset.zero;

  /// The top left corner of a picture larger than the window, in pixels.
  Offset _corner = Offset.zero;
  final _area = GlobalKey();
  Offset _minCorner = Offset.zero;
  bool _scrollbarDragging = false;
  final _focus = FocusNode(debugLabel: 'remote screen');
  String? _error;
  var _phase = RemotePhase.connecting;
  late int _retries = widget.reconnecting ? 12 : 0;
  Timer? _retry;
  RetainedPicture? _held;
  final _recovery = ReconnectWindow();

  /// This connection has shown a picture. Cleared by [reconnect].
  bool get connectedOnce => _connectedOnce;
  bool _connectedOnce = false;
  bool get _first => !_connectedOnce && !widget.reconnecting;

  void _expireRecovery() {
    if (!mounted) return;
    _retry?.cancel();
    unawaited(_events?.cancel());
    _events = null;
    unawaited(_viewer?.stop());
    _viewer = null;
    _clipboard?.close();
    _set(
      RemotePhase.failed,
      _first
          ? _recovery.detail ?? ReconnectWindow.firstTimeout
          : ReconnectWindow.timeout,
    );
  }
  Timer? _bitrateRetry;
  final _startupCodec = StartupVideoCodec();
  final _decodeNotice = DecodeNotice();
  final _nativeDisplayNotice = NativeDisplayNotice();
  late final _statsTracker = RemoteStatsTracker(
    update: (transform) {
      if (mounted) _stat(transform);
    },
  );
  ({String id, SessionBitrateRequest request})? _bitrateChange;
  int _bitrateRetries = 0;
  int? _confirmedBitrate;

  /// Resolution and route for the session bar.
  String? route;
  @override
  Size? get videoSize => _video;
  @override
  bool get canControl => _control && _phase == RemotePhase.streaming;

  // Include pending driver setup and permission prompts. A recovering viewer
  // can stay alive to display its last frame after the link has gone away.
  bool _microphoneRequested = false;

  void _stopMicrophone() {
    if (!_microphoneRequested) return;
    _microphoneRequested = false;
    _viewer?.setMicrophone(false).ignore();
  }

  Future<void> setMicrophone(
    bool enabled, {
    String? inputUid,
    bool installDriver = false,
  }) async {
    final viewer = _viewer;
    if (viewer == null || enabled && !canControl) {
      widget.onMicrophoneEvent?.call(const {'kind': 'microphone-unavailable'});
      return;
    }
    _microphoneRequested = enabled;
    try {
      await viewer.setMicrophone(
        enabled,
        inputUid: inputUid,
        installDriver: installDriver,
      );
    } on PlatformException {
      if (mounted && viewer == _viewer) {
        widget.onMicrophoneEvent?.call(const {
          'kind': 'microphone-state',
          'error': 'microphone-link-unavailable',
        });
      }
    } on MissingPluginException {
      if (mounted && viewer == _viewer) {
        widget.onMicrophoneEvent?.call(const {
          'kind': 'microphone-unavailable',
        });
      }
    }
  }

  late final KeyboardSettings _keyboard = widget.keyboard ?? KeyboardSettings();
  late final _keys = KeyPipeline(
    settings: _keyboard,
    viewerOs: switch (defaultTargetPlatform) {
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      _ => 'other',
    },
    hostOs: widget.target.platform,
  );

  /// The native hook is taking keys (see [RemoteScreen.sendShortcuts]).
  bool _hooked = false;
  bool _initialFocusDone = false;
  ORNativeBlurController? _nativeBlur;
  bool _nativeBlurActive = false;

  // The kept picture answers for itself until the new viewer has a frame.
  MultiScreenLayout? get _screens => _held == null ? widget.multiScreen?.merged : _held!.screens;
  MultiScreenTile? get _tile => _held == null ? widget.multiScreen?.mainTile : _held!.tile;
  MainVideoPath _mainVideoPath(ORRemoteViewer viewer) => MainVideoPath.select(
    platform: defaultTargetPlatform,
    nativeVideo: _held?.nativeVideo ?? (viewer.nativeVideo && !_nativeVideoUnavailable),
    hdr: _held?.hdr ?? _showHDR,
  );

  bool _usesMacNativeVideo(ORRemoteViewer? viewer) {
    if (defaultTargetPlatform != TargetPlatform.macOS || viewer == null) {
      return false;
    }
    if (_video == null && _held == null) return false;
    if (_screens != null || _tile != null) return false;
    return _mainVideoPath(viewer) == MainVideoPath.macMetal;
  }

  void _syncNativeBlur(BuildContext context, bool active) {
    final controller = ORNativeBlurScope.maybeControllerOf(context);
    if (controller == _nativeBlur && active == _nativeBlurActive) return;
    _nativeBlur = controller;
    _nativeBlurActive = active;
    if (controller == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      controller.active = _nativeBlurActive;
    });
  }
  Future<String>? _hookStart;
  StreamSubscription<Map<String, Object?>>? _hookEvents;

  // Remote host cursor shape applied to the local OS hardware cursor.
  bool _pointerInsidePicture = false;
  bool _remoteCursorApplied = false;
  String? _remoteCursorKey;
  ({
    Uint8List bytes,
    double logicalWidth,
    double logicalHeight,
    double hotX,
    double hotY,
  })? _remoteCursor;
  late final MouseCursor _remoteMouseCursor = _RemoteMouseCursor(
    onActivate: _onRemoteCursorEnter,
    onDispose: _onRemoteCursorExit,
  );

  // Assistance windows are routed under the partner ID, not the empty
  // account target. Use the same key for commands, events and cleanup.
  String get _controlKey => widget.target.isAssist
      ? 'assist:${widget.target.assistTarget}'
      : widget.target.target;

  /// For `open-remote ctl` (see ctl/session_control.dart).
  @override
  ORRemoteViewer? get viewer => _viewer;
  @override
  RemotePhase get phase => _phase;
  @override
  String? get error => _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Nothing is offered until the host says what it supports.
    widget.security?.send = _sendSession;
    widget.displays?.send = _sendDisplay;
    widget.multiScreen?.addListener(_multiScreenChanged);
    SessionControl.attach(_controlKey, this);
    widget.remoteWindows?.addListener(_remoteWindowsChanged);
    unawaited(_start());
    _focus.addListener(() {
      if (_focus.hasFocus) {
        _updateHook();
      } else {
        _pointerLock.unlock(reason: PointerLockReason.focusLost);
        _stopHook();
        _releaseKeys();
      }
    });
    _keyboard.addListener(_onKeyboardSettings);
    widget.displays?.addListener(_onDisplaysChanged);
  }

  void _onDisplaysChanged() {
    if (!mounted) return;
    _syncPointerLockGuard();
    _syncNativeTouchGuard();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (isCurrent != _routeCurrent) {
      _routeCurrent = isCurrent;
      if (!_routeCurrent) {
        _pointerLock.unlock(reason: PointerLockReason.overlay);
        _nativeTouch.cancelAll();
      }
    }
  }

  void _setState(VoidCallback fn) => setState(fn);

  void _multiScreenChanged() {
    if (!mounted) return;
    if (_nativeTouch.hasActive) _nativeTouch.cancelAll();
    _updateHook();
    setState(() {});
  }

  void _remoteWindowsChanged() {
    if (!mounted) return;
    widget.streamStalls?.setMainVideoPaused(
      widget.remoteWindows?.mainPaused == true,
    );
    _syncPointerLockGuard();
    _syncNativeTouchGuard();
    setState(() {});
  }

  @override
  void didUpdateWidget(RemoteScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.displays != widget.displays) {
      oldWidget.displays?.removeListener(_onDisplaysChanged);
      widget.displays?.addListener(_onDisplaysChanged);
    }
    if (oldWidget.muted != widget.muted) {
      _viewer?.setMuted(widget.muted);
      if (!widget.muted) _systemAudioNotice.unmuted(context);
    }
    if (oldWidget.smooth != widget.smooth) {
      unawaited(_viewer?.setSmooth(widget.smooth));
    }
    if (oldWidget.preferredLimit != widget.preferredLimit ||
        oldWidget.preferredFps != widget.preferredFps) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _restorePreferredQuality();
      });
    }
    if (oldWidget.localCursor != widget.localCursor) {
      _sendCursor();
      _onLocalCursorChanged(widget.localCursor);
    }
    if (oldWidget.pointerLockBlocked != widget.pointerLockBlocked &&
        widget.pointerLockBlocked) {
      _pointerLock.unlock(reason: PointerLockReason.overlay);
    }
    if (oldWidget.actualSize != widget.actualSize && !widget.actualSize) {
      _scrollbarDragging = false;
    }
    if (oldWidget.sendShortcuts != widget.sendShortcuts) {
      _tryInitialFocus();
      _updateHook();
    }
    _syncPointerLockGuard();
    _syncNativeTouchGuard();
  }

  /// Focuses the remote picture at most once when the initial stream becomes
  /// controllable, without stealing focus after the user blurs the picture or
  /// during recovery.
  void _tryInitialFocus() {
    if (_initialFocusDone || _recovery.active) return;
    if (widget.sendShortcuts && _control && _video != null) {
      _initialFocusDone = true;
      if (!_focus.hasFocus) _focus.requestFocus();
    }
  }

  /// Returns keyboard focus to the remote picture (e.g. after closing a toolbar
  /// popover or enabling system shortcuts), re-arming the keyboard hook.
  void focusPicture() {
    if (!mounted || _viewer == null || _video == null) return;
    _initialFocusDone = true;
    if (!_focus.hasFocus) {
      _focus.requestFocus();
    } else {
      _updateHook();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.streamStalls?.check();
    // The window went to the back: nothing may stay pressed over there.
    if (state != AppLifecycleState.resumed) {
      _pointerLock.unlock(reason: PointerLockReason.focusLost);
      _releaseKeys();
    } else if (_focus.hasFocus) {
      _updateHook();
    }
  }

  void _sendSession(SessionSecurity s, {int? volume}) {
    if (s.supports == null) return;
    _viewer?.setSession(
      _changeIds.next(),
      privacy: s.privacy,
      lockOnEnd: s.autoLock,
      muted: s.muted,
      restoreSound: s.restoreSound,
      volume: volume,
      virtualDisplay: s.virtualDisplay,
    );
  }

  void _sendCursor() {
    if (!_control) return;
    _viewer?.showRemoteCursor(!widget.localCursor);
    _viewer?.streamRemoteCursor(widget.localCursor);
    if (!widget.localCursor) {
      _clearLocalRemoteCursor();
    } else if (_pointerInsidePicture) {
      _applyLocalRemoteCursor();
    }
  }

  bool _onRemoteCursorEnter() {
    _pointerInsidePicture = true;
    if (widget.localCursor && _control && _remoteCursor != null) {
      _applyLocalRemoteCursor();
      return true;
    }
    _clearLocalRemoteCursor();
    return false;
  }

  void _onRemoteCursorExit() {
    _pointerInsidePicture = false;
    _clearLocalRemoteCursor();
  }

  void _applyLocalRemoteCursor() {
    final c = _remoteCursor;
    if (c == null || !widget.localCursor || !_control || _video == null) return;
    _remoteCursorApplied = true;
    unawaited(
      OpenRemoteNative.setRemoteCursor(
        bytes: c.bytes,
        logicalWidth: c.logicalWidth,
        logicalHeight: c.logicalHeight,
        hotX: c.hotX,
        hotY: c.hotY,
      ),
    );
  }

  void _clearLocalRemoteCursor() {
    if (!_remoteCursorApplied) return;
    _remoteCursorApplied = false;
    unawaited(OpenRemoteNative.resetRemoteCursor());
  }

  void _receiveCursorState(Object? raw) {
    if (raw is! Map || raw['available'] != true) {
      _remoteCursor = null;
      _remoteCursorKey = null;
      _clearLocalRemoteCursor();
      return;
    }
    final png = raw['png'] as String?;
    if (png == null || png.isEmpty || png.length > 7400) return;
    final hotX = ((raw['hotX'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
    final hotY = ((raw['hotY'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
    final logicalW = (raw['logicalWidth'] as num?)?.toDouble() ?? 0;
    final logicalH = (raw['logicalHeight'] as num?)?.toDouble() ?? 0;
    final key = '$png|$logicalW|$logicalH|$hotX|$hotY';
    if (key == _remoteCursorKey) {
      if (_pointerInsidePicture &&
          widget.localCursor &&
          _control &&
          !_remoteCursorApplied) {
        _applyLocalRemoteCursor();
      }
      return;
    }
    try {
      final bytes = base64Decode(png);
      if (bytes.isEmpty) return;
      _remoteCursorKey = key;
      _remoteCursor = (
        bytes: bytes,
        logicalWidth: logicalW,
        logicalHeight: logicalH,
        hotX: hotX,
        hotY: hotY,
      );
      if (_pointerInsidePicture && widget.localCursor && _control) {
        _applyLocalRemoteCursor();
      }
    } catch (_) {}
  }

  Future<void> _start() async {
    _systemAudioNotice.reset();
    widget.streamStalls?.beginConnection();
    _control = false;
    _setHostNativeTouch(false);
    _bitrateRetry?.cancel();
    _startupCodec.cancel();
    _decodeNotice.dismiss();
    _nativeDisplayNotice.dismiss();
    _bitrateChange = null;
    _confirmedBitrate = null;
    _restoreBitratePending = false;
    _initialHostFps = null;
    _requestedStreamFormat = null;
    _preferredFormatId = null;
    _formatRetry?.cancel();
    _formatRetry = null;
    _formatRetries = 0;
    widget.security?.startConnection();
    final t = widget.target;
    try {
      unawaited(_decodeNotice.load().then((_) => _checkSoftwareDecode()));
      unawaited(_startupCodec.load().then((_) {
        if (mounted) _restorePreferredQuality();
      }));
      final viewer = await ORRemoteViewer.start(
        server: t.currentServer,
        token: t.token,
        source: t.source,
        target: t.target,
        assistTarget: t.assistTarget,
        verifyCode: t.verifyCode,
        useFavoriteCode: t.useFavoriteCode,
        saveFavoriteCode: t.saveFavoriteCode,
        mode: t.mode,
        relayOnly: t.relayOnly,
        observeStreamHealth: widget.streamStalls != null,
        softwareDecode: await VideoChoice.softwareDecode(),
        allowNativeVideo:
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows,
      );
      if (!mounted || _phase == RemotePhase.failed) {
        unawaited(viewer.stop());
        return;
      }
      setState(() => _viewer = viewer);
      widget.multiScreen?.bind(viewer);
      widget.remoteWindows?.bind(viewer, waitForMainFrame: true);
      widget.unlock?.bind(viewer);
      _clipboard = SessionClipboard(viewer, active: () => _clipboardActive)
        ..setSyncEnabled(true);
      if (widget.muted) viewer.setMuted(true);
      unawaited(viewer.setSmooth(widget.smooth));
      _events = viewer.events.listen((event) {
        if (_viewer == viewer) _onEvent(event);
      });
      _updateHook();
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (_recovery.active) {
        _recovery.detail = e.message ?? e.code;
        _restart(delay: _recovery.next());
        return;
      }
      widget.launcher?.handle(const {'kind': 'error'}, null);
      _set(
        RemotePhase.failed,
        e.code == 'helper_missing' ? '缺少远控组件 open-remote，请重新安装' : '无法启动远控组件',
      );
    } on MissingPluginException {
      if (!mounted) return;
      widget.launcher?.handle(const {'kind': 'error'}, null);
      _set(RemotePhase.failed, '此平台暂不支持远程控制');
    }
  }

  void _set(RemotePhase phase, [String? message]) {
    if (_phase == RemotePhase.failed && phase == RemotePhase.ended) return;
    if (phase != RemotePhase.streaming) {
      _stopMicrophone();
      _pointerLock.unlock(reason: PointerLockReason.disconnected);
      _pointerLock.clearManualUnlock();
    }
    if (phase != RemotePhase.switching) {
      _held?.release();
      _held = null;
    }
    _phase = phase;
    if (phase == RemotePhase.failed) _recovery.end();
    if (message != null) _error = message;
    widget.onPhase(phase, message);
  }

  void _stat(RemoteStats Function(RemoteStats s) update) {
    final n = widget.stats;
    if (n != null) n.value = update(n.value);
  }

  void _restorePreferredQuality() {
    final stats = widget.stats?.value;
    final viewer = _viewer;
    if (stats == null || viewer == null || stats.pending || stats.codecPending ||
        widget.displays?.busy == true || _bitrateChange != null || _formatRetry != null) {
      return;
    }
    final refresh = widget.displays?.refreshMilliHz;
    final fps = widget.preferredFps ?? (refresh != null ? 240 : _initialHostFps ?? 60);
    final format = preferredStreamFormat(
      saved: widget.preferredLimit,
      screen: widget.displays?.desktopSize(stats),
      extendedSizes: stats.extendedSizes,
      modes: stats.streamModes,
      fps: streamDisplayFrameRate(fps, refresh),
    );
    if (format.fixedSize && experimentalStreamSize(format.limit)) {
      if (_startupCodec.take(stats) case final String codec) {
        _startupCodec.sent(_requestVideoCodec(codec));
        return;
      }
      if (_restoreBitratePending && widget.preferredBitrate != null) {
        _restoreBitratePending = false;
        final bitrate = widget.preferredBitrate!;
        setBitrate(bitrate == 0 ? null : bitrate);
        return;
      }
    }
    if (stats.formatReady && format != _requestedStreamFormat) {
      final first = _requestedStreamFormat == null;
      _requestedStreamFormat = format;
      if (!first || format.fixedSize || stats.limit != format.limit || stats.targetFps != format.fps) {
        final id = _changeIds.next();
        _preferredFormatId = id;
        widget.streamStalls?.settingsChanged();
        _stat((s) => s.copyWith(pending: true));
        viewer.setVideoFormat(id, format.limit.width.toInt(), format.limit.height.toInt(),
          format.fps, fixedSize: format.fixedSize);
        return;
      }
    }
    if (_startupCodec.take(stats) case final String codec) {
      _startupCodec.sent(_requestVideoCodec(codec));
      return;
    }
    if (_restoreBitratePending) {
      _restoreBitratePending = false;
      if (widget.preferredBitrate case final int bitrate) {
        setBitrate(bitrate == 0 ? null : bitrate);
      }
    }
  }

  final _changeIds = SessionChangeIds('c');

  @override
  SessionDisplays? get ctlDisplays => widget.displays;
  @override
  SessionMultiScreen? get ctlMultiScreen => widget.multiScreen;
  @override
  SessionSecurity? get ctlSecurity => widget.security;
  @override
  SessionWindows? get ctlWindows => widget.remoteWindows;

  @override
  String? setDisplayTiming(int width, int height, int refreshMilliHz) =>
      configureSessionDisplayTiming(
        widget.displays,
        width,
        height,
        refreshMilliHz,
      );

  /// A null selection restores adaptive bitrate without a user cap.
  @override
  void setBitrate(int? bitrate) {
    AppLogger.log('setting_change', {'setting': 'bitrate', 'value': bitrate ?? 0});
    _bitrateRetry?.cancel();
    _bitrateRetries = 0;
    _requestBitrate(bitrate);
  }

  void _requestBitrate(int? bitrate) {
    final viewer = _viewer;
    if (viewer == null) return;
    widget.streamStalls?.settingsChanged();
    final maximum = widget.stats?.value.maxBitrate ?? defaultSessionBitrate;
    final request = SessionBitrateRequest(bitrate, maximum);
    final id = _changeIds.next();
    _bitrateChange = (id: id, request: request);
    viewer.setBitrate(id, request.bps, automatic: request.automatic);
    _stat((s) => s.copyWith(bitrate: () => request.limit));
  }

  void _useH264() {
    if (mounted) setVideoCodec('h264');
  }

  void _checkSoftwareDecode() {
    if (!mounted) return;
    if (widget.stats?.value case final stats?) {
      _decodeNotice.softwareH265(context, stats, _useH264);
    }
  }

  void setSoftwareDecode(bool on) {
    if (!mounted) return;
    unawaited(VideoChoice.setSoftwareDecode(on));
    if (_phase != RemotePhase.streaming) return;
    if (widget.target.isAssist) {
      final zh = S.of(context).isZh;
      showSessionHint(
        context,
        zh ? '已保存解码方式，下次连接生效' : 'Decoding mode saved; applies on next connection',
      );
      return;
    }
    _decodeNotice.dismiss();
    _nativeDisplayNotice.dismiss();
    _initialFocusDone = false;
    _error = null;
    _recovery.end();
    _recovery.detail = null;
    _retries = 5;
    _restart(delay: Duration.zero);
  }

  void setVideoCodec(String preference) {
    final viewer = _viewer;
    final stats = widget.stats?.value;
    if (viewer == null || stats == null) {
      return;
    }
    if (widget.displays?.busy == true || !stats.canSelectCodec(preference)) {
      return;
    }
    if (isVideoChoice(preference)) {
      unawaited(VideoChoice.saveSessionCodec(preference));
    }
    _startupCodec.cancel();
    _decodeNotice.dismiss();
    _nativeDisplayNotice.dismiss();
    _releaseKeys();
    AppLogger.log('setting_change', {
      'setting': 'codec',
      'codec': codecSettings.contains(preference) ? preference : 'unknown',
    });
    _colorChange = stats.usesColorStream || isColorPreference(preference);
    _colorChangeCodec = (preference == 'h265-444' || preference == 'h265-hdr')
        ? preference
        : null;
    _lastRequestedCodec = preference;
    _requestVideoCodec(preference);
  }

  String _requestVideoCodec(String preference) {
    final id = _changeIds.next();
    _stat((s) => s.copyWith(codecPending: true));
    widget.streamStalls?.settingsChanged();
    _viewer!.setVideoCodec(id, preference);
    return id;
  }

  /// Switches the remote screen's resolution.
  @override
  void setDisplayMode(String mode) {
    if (requestSessionDisplayMode(
      viewer: _viewer,
      stats: widget.stats?.value,
      displays: widget.displays,
      streamStalls: widget.streamStalls,
      changeIds: _changeIds,
      mode: mode,
      skipIfSame: true,
    )) {
      _stat((s) => s.copyWith(pending: true));
    }
  }

  /// Fits the picture in [limit] (RemoteStats.original for full size) at
  /// [fps].
  @override
  void setVideoFormat(Size limit, int fps, {bool fixedSize = false}) {
    if (requestSessionVideoFormat(
      viewer: _viewer,
      stats: widget.stats?.value,
      displays: widget.displays,
      streamStalls: widget.streamStalls,
      changeIds: _changeIds,
      limit: limit,
      fixedSize: fixedSize,
      fps: fps,
    )) {
      _stat((s) => s.copyWith(pending: true));
    }
  }

  void _sendDisplay(Map<String, Object> command) {
    final kind = command['kind'];
    if (displayMutationKinds.contains(kind)) {
      widget.streamStalls?.settingsChanged();
      _statsTracker.cancelFrameStats();
      _stat(
        (s) =>
            s.copyWith(clearHostFrameStats: true, clearLocalFrameStats: true),
      );
    }
    if (kind != 'display-confirm' && kind != 'display-retry') _releaseKeys();
    _viewer?.displayCommand(command);
  }

  void _onEvent(Map<String, Object?> e) {
    if (!mounted) return;
    if (_systemAudioNotice.receive(context, e['kind'], muted: widget.muted)) return;
    if (_awdlNotice.receive(e)) {
      _awdlNotice.show(context, overPicture: true);
      return;
    }
    final stats = widget.stats?.value;
    widget.streamStalls?.event(
      e,
      adjusting:
          widget.displays?.busy == true ||
          _bitrateChange != null ||
          stats?.pending == true ||
          stats?.codecPending == true,
    );
    if (widget.unlock?.receive(_viewer, e) == true) return;
    _clipboard?.onEvent(e);
    widget.displays?.handle(e);
    if (widget.multiScreen?.receive(e) == true) {
      SessionControl.event(_controlKey, e);
      final state = e['multiscreen'];
      if (e['error'] is String || state is Map && state['error'] is String) {
        showSessionHint(context, S.of(context).multiScreenUnavailable, kind: SessionHintKind.error);
      }
      return;
    }
    final handledWindow = widget.remoteWindows?.receive(e) == true;
    if (e['kind'] == 'window-state') {
      widget.streamStalls?.setMainVideoPaused(
        widget.remoteWindows?.mainPaused == true,
      );
    }
    if (e['kind'] != 'error') widget.launcher?.handle(e, _viewer);
    SessionControl.event(_controlKey, e);
    if (handledWindow) {
      if (e['kind'] == 'window-error' && e['error'] is String) {
        showSessionHint(context, e['error'] as String, kind: SessionHintKind.error);
      } else if (e['kind'] == 'window-closed') {
        final name = (e['appName'] as String?)?.isNotEmpty == true
            ? e['appName'] as String
            : ((e['title'] as String?) ?? '');
        if (name.isNotEmpty) {
          showSessionHint(context, S.of(context).windowClosedNotice(name));
        }
      }
      return;
    }
    switch (e['kind']) {
      case 'cursor-state':
        _receiveCursorState(e['cursor']);
      case 'route':
        _statsTracker.applyRoute(e);
        route = e['route'] as String? ?? route;
      case 'stream-options':
        _stat((s) => s.applyStreamOptions(e));
      case 'video-adapted':
        showAdaptationNotice(context, e, fixedSize: _requestedStreamFormat?.fixedSize ?? false);
        _stat((s) => applyQualityOrVideoEvent(s, e, updateNative: true));
      case 'quality-ready':
      case 'video-applied':
        _stat((s) => applyQualityOrVideoEvent(s, e, updateNative: true));
        if (e['kind'] == 'quality-ready') {
          _initialHostFps ??= (e['fps'] as num?)?.toInt();
          _restoreBitratePending = true;
          _setHostNativeTouch(e['nativeTouch'] == true);
        } else if (_preferredFormatId == e['id']) {
          _preferredFormatId = null;
          _formatRetries = 0;
        }
      case 'native-display-ready':
        _nativeDisplayNotice.dismiss();
        if (!_nativeVideoUnavailable) {
          _stat((s) => s.copyWith(displayMode: DisplayRenderMode.native));
        }
      case 'native-display-unavailable':
        final first = !_nativeVideoUnavailable;
        setState(() => _nativeVideoUnavailable = true);
        _stat(
          (s) => s.copyWith(
            displayMode: DisplayRenderMode.compatibilityFallback,
          ),
        );
        if (first && e['why'] != 'device_lost') {
          _nativeDisplayNotice.showFallback(
            context,
            onRetry: widget.target.isAssist ? null : _retryNativeDisplay,
          );
        }
      case 'local-color-diagnostics':
        if (ColorDiagnostics.fromJson(e['colorDiagnostics']) case final diag?) {
          _stat((s) => s.copyWith(viewerColorDiagnostics: diag));
        }
      case 'color-track':
        _statsTracker.clearLocalStats();
        setState(() => _showHDR = e['codec'] == 'h265-hdr');
      case 'codec-options':
      case 'codec-applied':
      case 'codec-error':
        _stat(
          (s) => s
              .applyCodecEvent(e)
              .copyWith(clearLocalFrameStats: e['kind'] != 'codec-options'),
        );
        final retrying = _startupCodec.retry(e, () {
          if (mounted) _restorePreferredQuality();
        });
        if (e['kind'] == 'codec-error' && !retrying) {
          final isColorErr = _colorChange || e['id'] == 'color-fallback';
          final latest = widget.stats?.value ?? stats ?? const RemoteStats();
          if (isColorErr) {
            final failedCodec = _colorChangeCodec ??
                (latest.codec == 'h265-hdr' || _showHDR
                    ? 'h265-hdr'
                    : latest.codec == 'h265-444'
                    ? 'h265-444'
                    : null);
            if (failedCodec != null) {
              final attr = ColorAttribution.evaluate(
                feature: ColorFeature.fromCodec(failedCodec),
                negotiated: false,
                hdrActive: false,
                viewer: latest.viewerColorDiagnostics,
                host: latest.hostColorDiagnostics,
                runtimeError: e['error'] is String && (e['error'] as String).isNotEmpty
                    ? S.of(context).reason(e['error'] as String) ?? (e['error'] as String)
                    : S.of(context).videoColorError,
              );
              showColorUnavailableFeedback(
                context,
                attribution: attr,
                stats: latest,
                usePage: false,
                overrideText: S.of(context).videoColorError,
                kind: SessionHintKind.error,
              );
            } else {
              showVideoCodecErrorFeedback(
                context,
                message: S.of(context).videoColorError,
                stats: latest,
                usePage: false,
              );
            }
          } else {
            final base = _lastRequestedCodec == null
                ? 'h265'
                : splitVideoChoice(_lastRequestedCodec!).$1;
            showVideoCodecErrorFeedback(
              context,
              message: S.of(context).videoCodecError,
              stats: latest,
              usePage: false,
              initialFocus: VideoCapability.fromCodec(base),
            );
          }
        }
        if (e['kind'] != 'codec-options') {
          _colorChange = false;
          _colorChangeCodec = null;
          _lastRequestedCodec = null;
        }
        _checkSoftwareDecode();
      case 'linux-render-rate':
        _stat((s) => s.copyWith(renderRates: (
          decode: (e['decodeFps'] as num).toDouble(),
          texture: (e['textureFps'] as num).toDouble(),
        )));
      case 'decoder':
        _stat((s) => s.copyWith(decoder: e['decoder'] as String?));
        _checkSoftwareDecode();
      case 'decode-failed':
        if (widget.stats?.value case final stats?) {
          _decodeNotice.failed(context, stats, _useH264);
        }
      case 'frame-stats':
        _statsTracker.applyHostFrameStats(
          e,
          displaysBusy: widget.displays?.busy == true,
        );
      case 'local-frame-stats':
        _statsTracker.applyLocalFrameStats(
          e,
          displaysBusy: widget.displays?.busy == true,
        );
      case 'mode-applied':
        _stat((s) => applyModeAppliedEvent(s, e, updateSize: true));
      case 'capture-state':
        _stat((s) => applyCaptureStateEvent(s, e));
      case 'mode-error':
        _stat((s) => s.copyWith(pending: false));
        final error = S.of(context).reason(e['error'] as String?) ?? S.of(context).remoteFailed;
        showSessionHint(context, error, kind: SessionHintKind.error);
      case 'session-state':
        final state = e['session'];
        if (state is Map) {
          widget.security?.apply(state);
          if (_control) widget.security?.restorePreferences();
        }
      case 'microphone-available' ||
          'microphone-unavailable' ||
          'microphone-setup' ||
          'microphone-state':
        if (e['kind'] == 'microphone-unavailable' ||
            e['kind'] == 'microphone-state' && e['enabled'] != true) {
          _microphoneRequested = false;
        }
        widget.onMicrophoneEvent?.call(e);
      case 'video-error':
        _stat((s) => s.copyWith(pending: false));
        if (_preferredFormatId == e['id']) {
          _preferredFormatId = null;
          final error = e['error'] as String?;
          if (e['fatal'] != true && _formatRetries < 16 &&
              isRetryableBusyEvent(e)) {
            _formatRetries++;
            _requestedStreamFormat = null;
            _formatRetry = Timer(const Duration(milliseconds: 500), () {
              _formatRetry = null;
              if (mounted) _restorePreferredQuality();
            });
          } else {
            _formatRetries = 0;
            showSessionHint(context, S.of(context).reason(error) ?? S.of(context).remoteFailed, kind: SessionHintKind.error);
          }
        }
      case 'quality-applied':
      case 'quality-error':
        final change = _bitrateChange;
        if (change == null || change.id != e['id']) break;
        _bitrateChange = null;
        if (e['kind'] == 'quality-applied') {
          _confirmedBitrate = change.request.confirmedLimit(e['bitrate']);
          _stat((s) => s.copyWith(bitrate: () => _confirmedBitrate));
          break;
        }
        final error = e['error'] as String?;
        if (_bitrateRetries < 16 && isRetryableBusyEvent(e)) {
          _bitrateRetries++;
          _bitrateRetry = Timer(const Duration(milliseconds: 500), () {
            if (mounted) _requestBitrate(change.request.selected);
          });
          break;
        }
        _stat((s) => s.copyWith(bitrate: () => _confirmedBitrate));
        showSessionHint(context, error ?? S.of(context).videoQualityTimeout, kind: SessionHintKind.error);
      case 'state':
        switch (e['state']) {
          case 'waiting':
            if (!_recovery.active) _set(RemotePhase.waiting);
          case 'recovering':
            _recovery.begin(_expireRecovery, first: _first);
            _stat((s) => resetStatsForRecovery(_statsTracker, s));
            _set(RemotePhase.switching);
          case 'connected' when _video != null:
            _recovery.end();
            _set(RemotePhase.streaming);
            _sendCursor();
          case 'connected' when _phase == RemotePhase.connecting:
            _set(RemotePhase.preparingVideo);
        }
      case 'accepted':
        _retries = 0;
        _control = e['mode'] == 'control';
        if (!_control) {
          _pointerLock.unlock(reason: PointerLockReason.viewOnly);
          _nativeTouch.cancelAll();
        }
        if (_control) widget.security?.restorePreferences();
        _set(_recovery.active ? RemotePhase.switching : RemotePhase.connecting);
      case 'video-size':
        final wasRecovering = _recovery.active;
        _connectedOnce = true;
        _recovery.end();
        _recovery.detail = null;
        Size? parsedSize;
        _stat((s) {
          final (size, next) = applyVideoSizeEvent(s, e);
          parsedSize = size;
          return next;
        });
        final size =
            parsedSize ??
            Size(
              (e['width'] as num).toDouble(),
              (e['height'] as num).toDouble(),
            );
        setState(() => _video = size);
        if (_phase != RemotePhase.streaming) {
          _set(RemotePhase.streaming);
          _sendCursor();
          if (!wasRecovering) _tryInitialFocus();
          _updateHook();
        }
        widget.remoteWindows?.mainFrameReady();
      case 'error':
        _decodeNotice.dismiss();
        _clipboard?.close();
        _nativeDisplayNotice.dismiss();
        final codeError = widget.target.isAssist
            ? assistCodeError(context, e)
            : null;
        final message = codeError ?? e['error'] as String? ?? '连接失败';
        if (!widget.target.isAssist && _recovery.retry(e)) {
          _recovery.begin(_expireRecovery, first: _first);
          _recovery.detail = e['error'] as String?;
          _restart(delay: _recovery.next(immediate: e['errorCode'] == 'session_rejoin'));
          return;
        }
        _recovery.end();
        _recovery.detail = null;
        if (_retries > 0 &&
            (e['errorCode'] == null && message.contains('尚未开启') ||
                widget.reconnecting && message.contains('传入会话'))) {
          _retries--;
          _restart();
          return;
        }
        widget.launcher?.handle(e, _viewer);
        _set(RemotePhase.failed, message);
        if (codeError != null) widget.onAssistCodeError?.call(codeError);
      case 'ended':
        _decodeNotice.dismiss();
        _nativeDisplayNotice.dismiss();
        _recovery.end();
        _awdlNotice.close();
        _setHostNativeTouch(false);
        _nativeTouch.cancelAll();
        _remoteCursor = null;
        _remoteCursorKey = null;
        _clearLocalRemoteCursor();
        widget.multiScreen?.bind(null);
        _set(RemotePhase.ended, _error);
    }
    restoreDisplaysIfReady(
      widget.displays,
      e,
      ready:
          canControl &&
          widget.stats?.value.pending != true &&
          widget.stats?.value.codecPending != true &&
          _bitrateChange == null &&
          _bitrateRetry?.isActive != true,
    );
    switch (e['kind']) {
      case 'stream-options' || 'quality-ready' || 'video-applied' || 'video-error' ||
          'display-list' || 'display-confirmed' || 'display-error' ||
          'mode-applied' || 'mode-error' ||
          'codec-options' || 'codec-applied' || 'codec-error' ||
          'quality-applied' || 'quality-error':
        _restorePreferredQuality();
    }
  }

  void _retryNativeDisplay() {
    if (!mounted ||
        _phase != RemotePhase.streaming ||
        widget.target.isAssist) {
      return;
    }
    _nativeDisplayNotice.dismiss();
    _initialFocusDone = false;
    _error = null;
    _recovery.end();
    _recovery.detail = null;
    _retries = 5;
    _restart(delay: Duration.zero);
  }

  @override
  void reconnect() {
    if (_phase != RemotePhase.failed && _phase != RemotePhase.ended) {
      return;
    }
    _initialFocusDone = false;
    _connectedOnce = false;
    _error = null;
    _recovery.end();
    _recovery.detail = null;
    _retries = widget.target.isAssist ? 0 : 5;
    _restart(delay: Duration.zero);
  }

  void _restart({Duration delay = const Duration(seconds: 1)}) {
    _set(_recovery.active ? RemotePhase.switching : RemotePhase.connecting);
    _nativeDisplayNotice.dismiss();
    if (_recovery.active && _video != null && _viewer != null) {
      _held = RetainedPicture(
        _viewer!,
        _video!,
        _showHDR,
        nativeVideo: _viewer!.nativeVideo && !_nativeVideoUnavailable,
        multiScreen: widget.multiScreen,
      );
    }
    _video = null;
    widget.displays?.reset();
    _statsTracker.cancelFrameStats();
    // The old viewer's reply to a format or mode change never arrives.
    _stat(
      (s) => s.copyWith(
        clearHostFrameStats: true,
        clearLocalFrameStats: true,
        clearDisplayMode: true,
        clearDisplayHz: true,
        pending: false,
        codecPending: false,
      ),
    );
    widget.launcher?.reset();
    widget.onMicrophoneEvent?.call(const {'kind': 'microphone-unavailable'});
    unawaited(_events?.cancel());
    _events = null;
    final old = _viewer;
    _viewer = null;
    widget.multiScreen?.bind(null);
    widget.remoteWindows?.bind(null);
    _showHDR = false;
    _nativeVideoUnavailable = false;
    _colorChange = false;
    _remoteCursor = null;
    _remoteCursorKey = null;
    _clearLocalRemoteCursor();
    widget.unlock?.bind(null);
    _clipboard?.close();
    _clipboard = null;
    if (old != null && old != _held?.viewer) unawaited(old.stop());
    _retry?.cancel();
    _clipboardNoticeTimer?.cancel();
    _clipboardNotice = false;
    _clearPointerLockNotice();
    _pointerLock.unlock(reason: PointerLockReason.disconnected);
    _pointerLock.clearManualUnlock();
    _setHostNativeTouch(false);
    _nativeTouch.cancelAll();
    _retry = Timer(delay, () {
      if (mounted) unawaited(_start());
    });
  }

  @override
  void dispose() {
    _pointerLockNoticeTimer?.cancel();
    _pointerLock.dispose();
    _nativeTouch.cancelAll();
    _nativeTouch.dispose();
    _stopMicrophone();
    _clearLocalRemoteCursor();
    _held?.release();
    _recovery.end();
    _formatRetry?.cancel();
    _systemAudioNotice.reset();
    _awdlNotice.close();
    widget.displays?.removeListener(_onDisplaysChanged);
    widget.multiScreen?.removeListener(_multiScreenChanged);
    widget.remoteWindows?.removeListener(_remoteWindowsChanged);
    _statsTracker.cancelAll();
    SessionControl.detach(_controlKey, this);
    WidgetsBinding.instance.removeObserver(this);
    _keyboard.removeListener(_onKeyboardSettings);
    unawaited(_hookEvents?.cancel());
    _stopHook();
    if (widget.keyboard == null) _keyboard.dispose();
    if (widget.security?.send == _sendSession) widget.security?.send = null;
    if (widget.displays?.send == _sendDisplay) widget.displays?.send = null;
    _retry?.cancel();
    _bitrateRetry?.cancel();
    _startupCodec.cancel();
    _decodeNotice.dismiss();
    _nativeDisplayNotice.dismiss();
    _clipboardNoticeTimer?.cancel();
    _clipboard?.close();
    unawaited(_events?.cancel());
    final viewer = _viewer;
    widget.unlock?.bind(null);
    if (viewer != null) unawaited(viewer.stop());
    final blur = _nativeBlur;
    if (blur != null && _nativeBlurActive) {
      _nativeBlurActive = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        blur.active = false;
      });
    }
    _focus.dispose();
    super.dispose();
  }

  Size _box = Size.zero;

  /// Ctrl+Alt+Del on a Windows remote.
  void sendSas() {
    if (_control) _viewer?.sendSas();
  }

  Widget _pictureOutput(ORRemoteViewer viewer) {
    if (_screens case final layout?) {
      return MultiScreenPicture(layout: layout, mainTexture: viewer.textureId);
    }
    if (_tile case final tile?) {
      return Texture(textureId:tile.texture ?? viewer.textureId);
    }
    final texture = Texture(textureId: viewer.textureId);
    // SDR and HDR share one native view, so a change between them keeps it.
    return switch (_mainVideoPath(viewer)) {
      MainVideoPath.macMetal => StatsNativeVideo(
        id: viewer.id,
        child: AppKitView(
          key: ValueKey(viewer.id),
          viewType: 'openremote_native/native-video',
          creationParams: viewer.id,
          creationParamsCodec: const StandardMessageCodec(),
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
      ),
      MainVideoPath.windowsViewport => WindowsHdrViewport(
        key: ValueKey(viewer.id),
        viewer: viewer,
        visible: !widget.hideWindowsHdr && widget.remoteWindows?.mainPaused != true,
        exclusions: [
          ...widget.windowsHdrExclusions,
          _clipboardOverlay,
          _pointerLockOverlay,
        ],
        clip: _showsActualSize ? _area : null,
        child: texture,
      ),
      _ => texture,
    };
  }

  // Siblings of the input listener, so a local drag cannot become a
  // remote mouse gesture. The native picture is clipped to the same area.
  Widget _scrollbar(Axis axis, double extent, double offset) {
    final horizontal = axis == Axis.horizontal;
    return Positioned(
      key: ValueKey(axis),
      left: horizontal ? 0 : _box.width,
      top: horizontal ? _box.height : 0,
      width: horizontal ? _box.width : ActualSizeScrollbar.thickness,
      height: horizontal ? ActualSizeScrollbar.thickness : _box.height,
      child: TapRegion(
        groupId: _area,
        child: ActualSizeScrollbar(
          axis: axis,
          extent: extent,
          offset: offset,
          onScrollProgress: (p) => _scrollActualAxis(axis, p),
          onDraggingChanged: _setScrollbarDragging,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final viewer = _held?.viewer ?? _viewer;
    _syncNativeBlur(context, _usesMacNativeVideo(viewer));
    return LayoutBuilder(
      builder: (context, constraints) {
        _layoutPicture(constraints.biggest);
        final picture = _picture(_box);
        if (_pointerLock.locked) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_pointerLock.locked) return;
            final rect = _pointerLockRect();
            if (rect != null) {
              _pointerLock.updateRect(viewId: _currentViewId(), rect: rect);
            }
          });
        }
        final scene = Focus(
          focusNode: _focus,
          autofocus: true,
          skipTraversal: true,
          onKeyEvent: _key,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _pointer,
            onPointerMove: _pointer,
            onPointerHover: _pointer,
            onPointerUp: _pointer,
            onPointerCancel: _pointer,
            onPointerSignal: _scroll,
            onPointerPanZoomUpdate: _pan,
            child: MouseRegion(
              // 被控端鼠标: on desktop, native pointer lock owns hiding the local
              // cursor while captured so unlocking restores the OS cursor at once.
              // 主控端鼠标: apply the host's cursor bitmap to the local OS cursor.
              cursor: !_scrollbarDragging &&
                      _control &&
                      _video != null &&
                      widget.remoteWindows?.mainPaused != true
                  ? (widget.localCursor
                      ? _remoteMouseCursor
                      : (_pointerLock.supported
                          ? MouseCursor.defer
                          : SystemMouseCursors.none))
                  : MouseCursor.defer,
              child: Stack(
                key: _area,
                children: [
                  Positioned.fromRect(
                    rect: picture,
                    child: TapRegion(
                      groupId: _area,
                      behavior: HitTestBehavior.opaque,
                      onTapInside: (_) {
                        if (viewer != null && _video != null) {
                          _initialFocusDone = true;
                          _focus.requestFocus();
                        }
                      },
                      onTapOutside: (_) {
                        _initialFocusDone = true;
                        _focus.unfocus();
                      },
                      child: viewer != null && (_video != null || _held != null)
                          ? _pictureOutput(viewer)
                          : const SizedBox.expand(),
                    ),
                  ),
                  if (widget.remoteWindows?.mainPaused == true)
                    Positioned.fill(
                      child: ColoredBox(
                        color: const Color(0xD9121318),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 420),
                            child: Padding(
                              padding: const EdgeInsets.all(ORSpace.xl),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    AppIcons.windows,
                                    size: 36,
                                    color: Colors.white70,
                                  ),
                                  const SizedBox(height: ORSpace.md),
                                  Text(
                                    S.of(context).mainPausedTitle,
                                    textAlign: TextAlign.center,
                                    style: context.or.text.headline.copyWith(
                                      color: Colors.white,
                                    ),
                                  ),
                                  const SizedBox(height: ORSpace.xs),
                                  Text(
                                    S.of(context).mainPausedHint,
                                    textAlign: TextAlign.center,
                                    style: context.or.text.body.copyWith(
                                      color: Colors.white70,
                                    ),
                                  ),
                                  const SizedBox(height: ORSpace.lg),
                                  Wrap(
                                    spacing: ORSpace.sm,
                                    runSpacing: ORSpace.sm,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      ORButton(
                                        label: S.of(context).returnToFullscreenAction,
                                        onPressed: () =>
                                            widget.remoteWindows?.returnToFullscreen(),
                                      ),
                                      ORButton(
                                        label: S.of(context).openSingleWindow,
                                        variant: ORButtonVariant.secondary,
                                        onPressed: () {
                                          final rw = widget.remoteWindows;
                                          if (rw != null) {
                                            unawaited(showRemoteWindowPickerDialog(context, rw));
                                          }
                                        },
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (_pointerLockNotice case final notice?)
                    PointerLockBanner(
                      notice: notice,
                      shortcut: _pointerLockShortcutLabel(),
                      cardKey: _pointerLockOverlay,
                    ),
                  if (_clipboardNotice)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 24,
                      child: IgnorePointer(
                        child: Center(
                          child: SessionHintCard(
                            key: _clipboardOverlay,
                            leading: Icon(
                              SessionHintKind.error.icon,
                              size: 16,
                              color: SessionHintKind.error.color,
                            ),
                            text: S.of(context).clipboardUnavailable,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
        final horizontal = _box.height < constraints.maxHeight;
        final vertical = _box.width < constraints.maxWidth;
        return Stack(
          children: [
            Positioned.fromRect(rect: Offset.zero & _box, child: scene),
            if (horizontal) _scrollbar(Axis.horizontal, picture.width, -picture.left),
            if (vertical) _scrollbar(Axis.vertical, picture.height, -picture.top),
            if (horizontal && vertical)
              Positioned(
                left: _box.width,
                top: _box.height,
                right: 0,
                bottom: 0,
                child: ColoredBox(
                  key: const ValueKey('actual-size-corner'),
                  color: context.or.colors.surfaceMuted,
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Custom [MouseCursor] that delegates cursor ownership to the host's native
/// bitmap cursor while the pointer is inside the remote viewport, preventing
/// Flutter's [MouseTracker] from overwriting it with the basic arrow cursor.
class _RemoteMouseCursor extends MouseCursor {
  const _RemoteMouseCursor({required this.onActivate, required this.onDispose});

  final bool Function() onActivate;
  final VoidCallback onDispose;

  @override
  MouseCursorSession createSession(int device) =>
      _RemoteMouseCursorSession(this, device);

  @override
  String get debugDescription => 'RemoteMouseCursor';
}

class _RemoteMouseCursorSession extends MouseCursorSession {
  _RemoteMouseCursorSession(_RemoteMouseCursor super.cursor, super.device);

  @override
  _RemoteMouseCursor get cursor => super.cursor as _RemoteMouseCursor;

  @override
  Future<void> activate() async {
    if (!cursor.onActivate()) {
      await SystemChannels.mouseCursor.invokeMethod<void>(
        'activateSystemCursor',
        <String, dynamic>{'device': device, 'kind': 'basic'},
      );
    }
  }

  @override
  void dispose() {
    cursor.onDispose();
  }
}
