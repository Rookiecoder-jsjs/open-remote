// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Captures the local desktop pointer inside the remote session viewport and
/// streams native OS relative mouse deltas (`WM_INPUT` + `ClipCursor` on
/// Windows, `CGAssociateMouseAndMouseCursorPosition(false)` on macOS, GDK seat
/// pointer grab + recenter on Linux) while in 被控端鼠标 mode.
///
/// Native events pushed on [events]:
/// - `{kind: 'delta', dx: num, dy: num, viewId?: int}`
/// - `{kind: 'state', locked: bool, reason?: String, viewId?: int}`
abstract final class ORPointerLock {
  static const _channel = MethodChannel('openremote_native/pointer_lock');
  static final _events = StreamController<Map<String, Object?>>.broadcast();
  static bool _listening = false;

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  static Stream<Map<String, Object?>> get events {
    _listen();
    return _events.stream;
  }

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments;
      if (call.method == 'event' && args is Map) {
        _events.add(args.cast<String, Object?>());
      }
    });
  }

  static Map<String, Object?> _rectArgs(Rect? rect, int? viewId) => {
    'viewId': ?viewId,
    if (rect != null && rect.width > 0 && rect.height > 0) ...{
      'left': rect.left,
      'top': rect.top,
      'width': rect.width,
      'height': rect.height,
    },
  };

  /// Requests native pointer lock for the window owning [viewId] within [rect]
  /// (logical coordinates relative to that view's window). Returns true only if
  /// native capture succeeded.
  static Future<bool> lock({int? viewId, Rect? rect}) async {
    if (!supported) return false;
    _listen();
    try {
      return await _channel.invokeMethod<bool>('lock', _rectArgs(rect, viewId)) ==
          true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Updates the logical capture rect while locked (window resize / move /
  /// fullscreen change).
  static Future<void> updateRect({int? viewId, required Rect rect}) async {
    if (!supported || rect.width <= 0 || rect.height <= 0) return;
    try {
      await _channel.invokeMethod<void>('updateRect', _rectArgs(rect, viewId));
    } on MissingPluginException {
      // Unsupported or torn down.
    } on PlatformException {
      // Ignore during teardown.
    }
  }

  /// Releases native pointer lock and restores local cursor visibility &
  /// association.
  static Future<void> unlock({int? viewId}) async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>(
        'unlock',
        viewId == null ? null : <String, Object?>{'viewId': viewId},
      );
    } on MissingPluginException {
      // Not locked or unsupported.
    } on PlatformException {
      // Ignore during teardown.
    }
  }
}
