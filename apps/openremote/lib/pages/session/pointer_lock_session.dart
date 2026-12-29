// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'session_hint.dart';

/// Why pointer capture was acquired or released.
enum PointerLockReason {
  manual,
  focusLost,
  minimized,
  closed,
  overlay,
  modeChanged,
  disconnected,
  viewOnly,
}

typedef PointerLockRequest = Future<bool> Function({int? viewId, Rect? rect});
typedef PointerLockRectUpdate = Future<void> Function({int? viewId, required Rect rect});
typedef PointerLockRelease = Future<void> Function({int? viewId});

/// Coordinates desktop pointer capture (被控端鼠标) for a single remote video
/// surface (main session window or detached display/app viewport).
///
/// Owns async-lock race cancellation, fractional delta accumulation & chunking
/// (`[-1200, 1200]`), capture-click button release swallowing, and native
/// focus-loss/minimize/close synchronization.
class PointerLockSession {
  PointerLockSession({
    required this.onStateChanged,
    required this.onMoveRelative,
    this.onTransition,
    PointerLockRequest? requestLock,
    PointerLockRectUpdate? updateLockRect,
    PointerLockRelease? requestUnlock,
    Stream<Map<String, Object?>>? events,
    bool Function()? isSupported,
  }) : _requestLock = requestLock ?? ORPointerLock.lock,
       _updateLockRect = updateLockRect ?? ORPointerLock.updateRect,
       _requestUnlock = requestUnlock ?? ORPointerLock.unlock,
       _events = events ?? ORPointerLock.events,
       _isSupported = isSupported ?? (() => ORPointerLock.supported);

  final VoidCallback onStateChanged;
  final void Function(int dx, int dy) onMoveRelative;
  final void Function(bool locked, PointerLockReason reason)? onTransition;
  final PointerLockRequest _requestLock;
  final PointerLockRectUpdate _updateLockRect;
  final PointerLockRelease _requestUnlock;
  final Stream<Map<String, Object?>> _events;
  final bool Function() _isSupported;

  StreamSubscription<Map<String, Object?>>? _sub;
  bool _locked = false;
  bool _pending = false;
  bool _manuallyUnlocked = false;
  bool _disposed = false;
  int _generation = 0;
  int? _viewId;
  Rect? _lastRect;
  double _remDx = 0;
  double _remDy = 0;
  int _swallowButtons = 0;

  bool get supported => _isSupported();
  bool get locked => _locked;
  bool get pending => _pending;
  bool get manuallyUnlocked => _manuallyUnlocked;

  void _ensureListening() {
    if (_sub != null || _disposed || !supported) return;
    _sub = _events.listen(_onNativeEvent);
  }

  /// Requests native pointer capture inside [rect] (window logical coords).
  /// [swallowButtons] records any mouse button mask from the click that
  /// triggered capture so its matching release is not leaked to the remote.
  Future<bool> lock({int? viewId, Rect? rect, int swallowButtons = 0}) async {
    if (_disposed || !supported) return false;
    _ensureListening();
    if (_locked) {
      if (rect != null) updateRect(viewId: viewId, rect: rect);
      return true;
    }
    if (_pending) return false;
    _viewId = viewId;
    _lastRect = rect;
    _pending = true;
    _manuallyUnlocked = false;
    _swallowButtons |= swallowButtons;
    final gen = ++_generation;

    bool ok = false;
    try {
      ok = await _requestLock(viewId: viewId, rect: rect);
    } catch (_) {
      ok = false;
    }

    if (_disposed || gen != _generation) {
      if (ok) unawaited(_requestUnlock(viewId: viewId));
      return false;
    }
    _pending = false;
    if (!ok) {
      _swallowButtons = 0;
      return false;
    }
    _locked = true;
    _remDx = 0;
    _remDy = 0;
    onStateChanged();
    onTransition?.call(true, PointerLockReason.manual);
    return true;
  }

  /// Updates the native capture rect while locked (resize / fullscreen change).
  void updateRect({int? viewId, required Rect rect}) {
    if (_disposed || !_locked || rect.width <= 1 || rect.height <= 1) return;
    final prev = _lastRect;
    if (prev != null &&
        (prev.left - rect.left).abs() < 0.5 &&
        (prev.top - rect.top).abs() < 0.5 &&
        (prev.width - rect.width).abs() < 0.5 &&
        (prev.height - rect.height).abs() < 0.5) {
      return;
    }
    _lastRect = rect;
    unawaited(_updateLockRect(viewId: viewId ?? _viewId, rect: rect));
  }

  /// Releases pointer lock if currently locked or pending.
  void unlock({required PointerLockReason reason, bool notifyNative = true}) {
    final wasLocked = _locked;
    final wasPending = _pending;
    if (!wasLocked && !wasPending) {
      if (reason == PointerLockReason.manual) _manuallyUnlocked = true;
      return;
    }
    ++_generation;
    _locked = false;
    _pending = false;
    _remDx = 0;
    _remDy = 0;
    _swallowButtons = 0;
    _lastRect = null;
    if (reason == PointerLockReason.manual) _manuallyUnlocked = true;
    if (notifyNative && supported) {
      unawaited(_requestUnlock(viewId: _viewId));
    }
    if (wasLocked && !_disposed) {
      onStateChanged();
      onTransition?.call(false, reason);
    }
  }

  void clearManualUnlock() {
    _manuallyUnlocked = false;
  }

  /// Consumes and reports whether [flag] belongs to the initial click that
  /// triggered capture (and must not emit a remote button-up).
  bool consumeSwallowedButton(int flag, {required bool down}) {
    if (_swallowButtons & flag == 0) return false;
    if (!down) _swallowButtons &= ~flag;
    return true;
  }

  void clearSwallowedButtons() {
    _swallowButtons = 0;
  }

  void _onNativeEvent(Map<String, Object?> e) {
    if (_disposed) return;
    final rawViewId = e['viewId'];
    if (rawViewId is num && _viewId != null && rawViewId.toInt() != _viewId) {
      return;
    }
    switch (e['kind']) {
      case 'delta':
        if (!_locked) return;
        final dx = (e['dx'] as num?)?.toDouble() ?? 0;
        final dy = (e['dy'] as num?)?.toDouble() ?? 0;
        if (!dx.isFinite || !dy.isFinite || (dx == 0 && dy == 0)) return;
        _remDx += dx;
        _remDy += dy;
        var tx = _remDx.truncate();
        var ty = _remDy.truncate();
        _remDx -= tx;
        _remDy -= ty;
        while (tx != 0 || ty != 0) {
          final stepX = tx.clamp(-1200, 1200);
          final stepY = ty.clamp(-1200, 1200);
          onMoveRelative(stepX, stepY);
          tx -= stepX;
          ty -= stepY;
        }
      case 'state':
        if (e['locked'] == false) {
          final reason = switch (e['reason']) {
            'minimized' => PointerLockReason.minimized,
            'closed' => PointerLockReason.closed,
            'manual' => PointerLockReason.manual,
            _ => PointerLockReason.focusLost,
          };
          unlock(reason: reason, notifyNative: false);
        }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unlock(reason: PointerLockReason.closed, notifyNative: true);
    unawaited(_sub?.cancel());
    _sub = null;
  }
}

enum PointerLockNotice { ready, locked, unlocked }

/// Top-of-viewport transient pill shown briefly when pointer lock changes.
class PointerLockBanner extends StatelessWidget {
  const PointerLockBanner({
    super.key,
    required this.notice,
    required this.shortcut,
    this.cardKey,
  });

  final PointerLockNotice notice;
  final String shortcut;
  final Key? cardKey;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final (before, after) = switch (notice) {
      PointerLockNotice.ready => (s.clickOrPress, s.lockPointer),
      PointerLockNotice.locked => (mac ? s.mouseLocked : s.pressToRelease, s.releasePointer),
      PointerLockNotice.unlocked => (s.clickOrPressAfterUnlock, s.relockPointer),
    };
    final icon = Icon(
      notice == PointerLockNotice.locked ? Icons.mouse_outlined : Icons.lock_open_rounded,
      size: 16,
      color: Colors.white,
    );
    return Positioned(
      left: 8,
      right: 8,
      top: 14,
      child: IgnorePointer(
        child: Center(
          child: Semantics(
            liveRegion: true,
            child: mac
                ? _macCard(context, icon, before, after)
                : SessionHintCard(
                    key: cardKey,
                    leading: icon,
                    text: '$before $shortcut $after',
                  ),
          ),
        ),
      ),
    );
  }

  // The detached window also receives a display label over IPC. Only split
  // modifier symbols, so a custom key like F12 or Space stays on a single cap.
  static final _macKeys = RegExp(r'[⌃⌥⇧⌘]|[^⌃⌥⇧⌘]+');

  Widget _macCard(BuildContext context, Widget icon, String before, String after) {
    final text = context.or.text.body.copyWith(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      color: Colors.white,
      decoration: TextDecoration.none,
    );
    return SessionCardSurface(
      key: cardKey,
      maxWidth: 340,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(width: 6),
          Flexible(
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 4,
              children: [
                Text(before, style: text),
                Padding(
                  padding: const EdgeInsets.only(left: 9, right: 7),
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 3,
                    runSpacing: 3,
                    children: [
                      for (final match in _macKeys.allMatches(shortcut))
                        _keyCap(match[0]!, text),
                    ],
                  ),
                ),
                Text(after, style: text),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _keyCap(String label, TextStyle text) {
    return Container(
      constraints: const BoxConstraints(minWidth: 23, minHeight: 22),
      padding: const EdgeInsets.symmetric(horizontal: 3),
      decoration: BoxDecoration(
        color: const Color(0x18FFFFFF),
        border: Border.all(color: const Color(0x55FFFFFF), width: .6),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          label,
          semanticsLabel: switch (label) {
            '⌃' => 'Control',
            '⌥' => 'Option',
            '⇧' => 'Shift',
            '⌘' => 'Command',
            '↩' => 'Return',
            _ => null,
          },
          style: text.copyWith(
            // Apple Symbols draws Return much smaller than the modifiers.
            fontFamily: label == '↩' ? 'Lucida Grande' : null,
            fontSize: 15,
            height: 1.08,
          ),
        ),
      ),
    );
  }
}
