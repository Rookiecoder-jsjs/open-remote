// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';

import '../../keyboard.dart';
import 'session_ipc_protocol.dart';
import 'session_ipc_transport.dart';
import 'session_viewport_canvas.dart';
import 'session_window_shell.dart';

/// Unified child session window page (`ViewportKind.display` or `ViewportKind.appWindow`).
///
/// Renders the exact same [SessionWindowShell] (46px toolbar, Control Center,
/// Security & Network popovers, Fullscreen Floating Ball, and shared
/// `SessionNetworkOverlay` with per-window stream stats) as the main session
/// window, paired with a zero-copy [SessionViewportCanvas].
class SessionViewportPage extends StatefulWidget {
  const SessionViewportPage({
    super.key,
    required this.client,
    this.leadingInset = 0,
    this.trailing,
    this.onCloseWindow,
    this.fullScreenListenable,
    this.nativeViewOverride,
    this.inputSenderOverride,
    this.enableNativeWindowHooks = true,
  });

  final SessionViewClient client;
  final double leadingInset;
  final Widget? trailing;
  final FutureOr<void> Function()? onCloseWindow;
  final ValueListenable<bool>? fullScreenListenable;
  final Widget? nativeViewOverride;
  final StreamInputSender? inputSenderOverride;
  final bool enableNativeWindowHooks;

  @override
  State<SessionViewportPage> createState() => SessionViewportPageState();
}

class _ChildViewportClientProxy implements SessionViewClient {
  _ChildViewportClientProxy(this._inner, this._onDetach);

  final SessionViewClient _inner;
  final Future<void> Function(String reason) _onDetach;

  @override
  ValueListenable<SessionSharedState> get shared => _inner.shared;

  @override
  ValueListenable<WindowViewportState> get viewport => _inner.viewport;

  @override
  Future<void> dispatch(SessionCommand command) => _inner.dispatch(command);

  @override
  void reportViewportMetrics({
    required double width,
    required double height,
    required double scale,
    required bool fullScreen,
    required bool visible,
  }) => _inner.reportViewportMetrics(
    width: width,
    height: height,
    scale: scale,
    fullScreen: fullScreen,
    visible: visible,
  );

  @override
  Future<void> detach({required String reason}) => _onDetach(reason);

  @override
  void dispose() {}
}

class SessionViewportPageState extends State<SessionViewportPage> {
  final _canvasKey = GlobalKey<SessionViewportCanvasState>();
  late _ChildViewportClientProxy _proxyClient;

  StreamSubscription<void>? _closingSub;
  StreamSubscription<void>? _dragEndedSub;
  String? _attachedToken;
  Size? _lastRemoteCanvasSize;
  Size _lastLocalSize = Size.zero;
  bool _closingByHost = false;
  bool _detachedNotified = false;
  bool _menuOpen = false;
  bool _menuMounted = false;

  ValueListenable<bool> get _fullScreen =>
      widget.fullScreenListenable ?? OpenRemoteNative.fullScreen;

  @override
  void initState() {
    super.initState();
    _proxyClient = _ChildViewportClientProxy(widget.client, _handleLocalDetach);
    widget.client.viewport.addListener(_onViewportChanged);
    _onViewportChanged();

    if (widget.enableNativeWindowHooks) {
      unawaited(OpenRemoteNative.watchFullScreen());
      _closingSub = OpenRemoteNative.windowClosing.listen((_) {
        if (!_closingByHost && !_detachedNotified) {
          _detachedNotified = true;
          unawaited(widget.client.detach(reason: 'user_close'));
        }
      });
      _dragEndedSub = OpenRemoteNative.windowDragEnded.listen((_) {
        unawaited(_checkDockDrop());
      });
    }
  }

  @override
  void didUpdateWidget(covariant SessionViewportPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) {
      oldWidget.client.viewport.removeListener(_onViewportChanged);
      _proxyClient = _ChildViewportClientProxy(widget.client, _handleLocalDetach);
      widget.client.viewport.addListener(_onViewportChanged);
      _onViewportChanged();
    }
  }

  @override
  void dispose() {
    widget.client.viewport.removeListener(_onViewportChanged);
    unawaited(_closingSub?.cancel());
    unawaited(_dragEndedSub?.cancel());
    if (widget.enableNativeWindowHooks && _attachedToken != null) {
      final token = _attachedToken!;
      _attachedToken = null;
      unawaited(ORRemote.detachStreamWindow(token));
    }
    super.dispose();
  }

  void _onViewportChanged() {
    final vp = widget.client.viewport.value;
    final token = vp.streamToken;
    if (widget.enableNativeWindowHooks && token != _attachedToken) {
      if (_attachedToken != null && _attachedToken!.isNotEmpty) {
        unawaited(ORRemote.detachStreamWindow(_attachedToken!));
      }
      _attachedToken = token;
      if (token != null && token.isNotEmpty) {
        unawaited(_attachStreamWithRetry(token));
      }
    }
    if (vp.kind == ViewportKind.appWindow && widget.enableNativeWindowHooks) {
      final remoteSize = vp.remoteCanvasSize ?? vp.remoteLogicalSize;
      if (remoteSize != null && !remoteSize.isEmpty) {
        final prev = _lastRemoteCanvasSize;
        _lastRemoteCanvasSize = remoteSize;
        if (prev != null &&
            ((prev.width - remoteSize.width).abs() >= 2 ||
                (prev.height - remoteSize.height).abs() >= 2) &&
            ((_lastLocalSize.width - remoteSize.width).abs() >= 2 ||
                (_lastLocalSize.height - remoteSize.height).abs() >= 2)) {
          _canvasKey.currentState?.suppressResizeMetricsFor(
            const Duration(milliseconds: 650),
          );
          unawaited(
            ORRemote.resizeStreamWindow(
              width: remoteSize.width,
              height: remoteSize.height,
            ),
          );
        }
      }
    }
  }

  Future<void> _attachStreamWithRetry(String token) async {
    final ok = await ORRemote.attachStreamWindow(token);
    if (ok || !mounted || _attachedToken != token || _closingByHost) return;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted || _attachedToken != token || _closingByHost) return;
    await ORRemote.attachStreamWindow(token);
  }

  Future<void> _checkDockDrop() async {
    if (_closingByHost || _detachedNotified) return;
    final vp = widget.client.viewport.value;
    if (vp.kind != ViewportKind.display) return;
    final token = vp.streamToken;
    if (token == null || token.isEmpty) return;
    final overMainStrip = await ORRemote.checkStreamDockDrop(token);
    if (!mounted || !overMainStrip || _closingByHost) return;
    await _handleLocalDetach('dock_drop');
  }

  Future<void> _handleLocalDetach(String reason) async {
    if (_detachedNotified) return;
    _detachedNotified = true;
    _closingByHost = true;
    if (widget.enableNativeWindowHooks && _attachedToken != null) {
      final token = _attachedToken!;
      _attachedToken = null;
      await ORRemote.detachStreamWindow(token);
    }
    await widget.client.detach(reason: reason);
    await _closeWindow();
  }

  /// Closes this child window cleanly on behalf of the main coordinator (e.g.,
  /// `session.closed`, switching back to single display mode, or remote app exit).
  Future<void> closeFromHost() async {
    if (_closingByHost) return;
    _closingByHost = true;
    _detachedNotified = true;
    if (widget.enableNativeWindowHooks && _attachedToken != null) {
      final token = _attachedToken!;
      _attachedToken = null;
      await ORRemote.detachStreamWindow(token);
    }
    await _closeWindow();
  }

  Future<void> _closeWindow() async {
    final closer = widget.onCloseWindow;
    if (closer != null) {
      await closer();
    } else {
      await OpenRemoteNative.closeWindow();
    }
  }

  void _handleLocalShortcut(LocalShortcut shortcut) {
    switch (shortcut) {
      case LocalShortcut.nextDisplay:
        unawaited(widget.client.dispatch(SessionCommand.nextDisplay()));
      case LocalShortcut.toggleView:
        final nextView = !widget.client.shared.value.viewOnly;
        unawaited(widget.client.dispatch(SessionCommand.setViewMode(nextView)));
      case LocalShortcut.fullScreen:
        unawaited(OpenRemoteNative.toggleFullScreen());
      case LocalShortcut.togglePointerLock:
      case LocalShortcut.miniWindow:
      case LocalShortcut.toolbar:
      case LocalShortcut.annotate:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SessionWindowShell(
      client: _proxyClient,
      leadingInset: widget.leadingInset,
      trailing: widget.trailing,
      fullScreenListenable: widget.fullScreenListenable,
      onMenuOpenChanged: (open) {
        if (_menuOpen != open) setState(() => _menuOpen = open);
      },
      onMenuMountedChanged: (shown) {
        if (_menuMounted != shown) setState(() => _menuMounted = shown);
      },
      onPictureFocusRequested: () => _canvasKey.currentState?.focusCanvas(),
      onExit: () => unawaited(
        widget.client.dispatch(SessionCommand.disconnect()),
      ),
      videoBuilder: (context, shared, viewport, showTitleBar) =>
          SessionViewportCanvas(
            key: _canvasKey,
            shared: shared,
            viewport: viewport,
            pointerLockBlocked: _menuOpen || _menuMounted,
            nativeViewOverride: widget.nativeViewOverride,
            inputSenderOverride: widget.inputSenderOverride,
            onLocalShortcut: _handleLocalShortcut,
            onAppWindowFocus: viewport.kind == ViewportKind.appWindow
                ? () => unawaited(
                    widget.client.dispatch(
                      SessionCommand.focusRemoteWindow(
                        viewport.slot,
                        viewport.epoch,
                      ),
                    ),
                  )
                : null,
            onMetrics: (width, height, scale) {
              _lastLocalSize = Size(width, height);
              widget.client.reportViewportMetrics(
                width: width,
                height: height,
                scale: scale,
                fullScreen: _fullScreen.value,
                visible: true,
              );
            },
          ),
    );
  }
}
