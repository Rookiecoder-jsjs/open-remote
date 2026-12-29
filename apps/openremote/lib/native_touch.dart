// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';

/// Optional remote target metadata attached to a multi-touch frame when
/// targeting a merged multi-screen tile or a single remote window.
@immutable
class NativeTouchTarget {
  const NativeTouchTarget({
    this.targetDisplay,
    this.multiScreenEpoch = 0,
    this.targetWindow = 0,
    this.windowEpoch = 0,
  });

  final String? targetDisplay;
  final int multiScreenEpoch;
  final int targetWindow;
  final int windowEpoch;

  bool get isDefault =>
      (targetDisplay == null || targetDisplay!.isEmpty) &&
      multiScreenEpoch == 0 &&
      targetWindow == 0 &&
      windowEpoch == 0;

  Map<String, Object> toJson() => {
    if (targetDisplay != null &&
        targetDisplay!.isNotEmpty &&
        multiScreenEpoch > 0) ...{
      'targetDisplay': targetDisplay!,
      'multiScreenEpoch': multiScreenEpoch,
    },
    if (targetWindow != 0 && windowEpoch > 0) ...{
      'targetWindow': targetWindow,
      'windowEpoch': windowEpoch,
    },
  };

  @override
  bool operator ==(Object other) =>
      other is NativeTouchTarget &&
      other.targetDisplay == targetDisplay &&
      other.multiScreenEpoch == multiScreenEpoch &&
      other.targetWindow == targetWindow &&
      other.windowEpoch == windowEpoch;

  @override
  int get hashCode =>
      Object.hash(targetDisplay, multiScreenEpoch, targetWindow, windowEpoch);
}

class _ActiveTouch {
  _ActiveTouch(this.slot, this.x16, this.y16);

  final int slot;
  int x16;
  int y16;
}

class _PendingTouch {
  const _PendingTouch(this.phase, this.x16, this.y16);

  final int phase;
  final int x16;
  final int y16;
}

/// Tracks up to 10 simultaneous mobile touch pointers (`PointerDown`/`Move`/
/// `Up`/`Cancel`), maps them to compact `0..9` slots and `0..65535` integer
/// coordinates, coalesces multi-finger frames per event turn so 10-finger
/// gestures stay well under the 384-byte wire packet limit and agent rate
/// budget, and guarantees synchronous full cancellation on interruptions.
class NativeTouchController {
  NativeTouchController({
    required this.onSend,
    this.minMoveInterval = const Duration(milliseconds: 8),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const int maxContacts = 10;
  static const int maxCoord = 65535;

  static const int phaseDown = 1;
  static const int phaseMove = 2;
  static const int phaseUp = 3;
  static const int phaseCancel = 4;

  final void Function(Map<String, Object?> payload) onSend;
  final Duration minMoveInterval;
  final DateTime Function() _now;

  final Map<int, _ActiveTouch> _active = {};
  final Set<int> _ignoredPointers = {};
  final Map<int, _PendingTouch> _pending = {};

  int _usedSlotsMask = 0;
  int _pendingEndSlotsMask = 0;
  NativeTouchTarget _activeTarget = const NativeTouchTarget();
  bool _hasTransition = false;
  bool _hasSentActive = false;
  bool _microtaskScheduled = false;
  Timer? _moveTimer;
  DateTime? _lastMoveSentAt;

  /// Whether any touch contact is currently active locally or still active on
  /// the remote host.
  bool get hasActive => _active.isNotEmpty || _hasSentActive || _pending.isNotEmpty;

  /// Number of currently pressed fingers tracked locally (`0..10`).
  int get activeCount => _active.length;

  /// Active target display/window locked when the current touch group began.
  NativeTouchTarget get activeTarget => _activeTarget;

  /// Whether [pointer] is actively tracked or was explicitly ignored by this
  /// controller (so its follow-up move/up/cancel stays isolated from mouse
  /// gesture recognizers).
  bool tracksPointer(int pointer) =>
      _active.containsKey(pointer) || _ignoredPointers.contains(pointer);

  static int quantizeCoord(double value) {
    if (!value.isFinite) return 0;
    return (value.clamp(0.0, 1.0) * maxCoord).round().clamp(0, maxCoord);
  }

  void handleDown({
    required int pointer,
    required Offset normalized,
    NativeTouchTarget target = const NativeTouchTarget(),
  }) {
    if (_active.containsKey(pointer)) return;
    if (_active.length >= maxContacts) {
      _ignoredPointers.add(pointer);
      return;
    }
    if (_active.isNotEmpty && _activeTarget != target) {
      // Keep one consistent target display/window per multi-touch frame.
      _ignoredPointers.add(pointer);
      return;
    }
    if (_active.isEmpty && _pending.isNotEmpty && _activeTarget != target) {
      flush();
    }
    int? slot = _allocSlot(_usedSlotsMask | _pendingEndSlotsMask);
    if (slot == null && _pendingEndSlotsMask != 0) {
      // Flush pending endings first so their Win32 slots become free cleanly.
      flush();
      slot = _allocSlot(_usedSlotsMask | _pendingEndSlotsMask);
    }
    if (slot == null) {
      _ignoredPointers.add(pointer);
      return;
    }
    final x16 = quantizeCoord(normalized.dx);
    final y16 = quantizeCoord(normalized.dy);
    if (_active.isEmpty) _activeTarget = target;
    _usedSlotsMask |= 1 << slot;
    _active[pointer] = _ActiveTouch(slot, x16, y16);
    _pending[slot] = _PendingTouch(phaseDown, x16, y16);
    _hasTransition = true;
    _scheduleImmediateFlush();
  }

  void handleMove({
    required int pointer,
    required Offset normalized,
  }) {
    if (_ignoredPointers.contains(pointer)) return;
    final contact = _active[pointer];
    if (contact == null) return;
    final x16 = quantizeCoord(normalized.dx);
    final y16 = quantizeCoord(normalized.dy);
    if (x16 == contact.x16 && y16 == contact.y16) return;
    contact
      ..x16 = x16
      ..y16 = y16;
    final existingPending = _pending[contact.slot];
    if (existingPending != null && existingPending.phase == phaseDown) {
      _pending[contact.slot] = _PendingTouch(phaseDown, x16, y16);
    } else {
      _pending[contact.slot] = _PendingTouch(phaseMove, x16, y16);
    }
    _scheduleFlush();
  }

  void handleUp({
    required int pointer,
    required Offset normalized,
    bool cancel = false,
  }) {
    if (_ignoredPointers.remove(pointer)) return;
    final contact = _active.remove(pointer);
    if (contact == null) return;
    final x16 = quantizeCoord(normalized.dx);
    final y16 = quantizeCoord(normalized.dy);
    final existingPending = _pending[contact.slot];
    if (existingPending != null && existingPending.phase == phaseDown) {
      // Ensure a single-turn fast tap still delivers Down before Up.
      flush();
    }
    _usedSlotsMask &= ~(1 << contact.slot);
    _pendingEndSlotsMask |= 1 << contact.slot;
    _pending[contact.slot] = _PendingTouch(
      cancel ? phaseCancel : phaseUp,
      x16,
      y16,
    );
    _hasTransition = true;
    _scheduleImmediateFlush();
  }

  /// Synchronously cancels every active contact on the remote host and resets
  /// all local tracking state. Safe to call repeatedly.
  void cancelAll() {
    _moveTimer?.cancel();
    _moveTimer = null;
    _microtaskScheduled = false;
    final shouldNotifyRemote = _hasSentActive;
    _active.clear();
    _ignoredPointers.clear();
    _pending.clear();
    _usedSlotsMask = 0;
    _pendingEndSlotsMask = 0;
    _activeTarget = const NativeTouchTarget();
    _hasTransition = false;
    _hasSentActive = false;
    if (shouldNotifyRemote) {
      onSend(const {'kind': 'touch', 'tc': true});
    }
  }

  /// Immediately emits any queued contact transitions/moves as a single
  /// compact frame.
  void flush() {
    _moveTimer?.cancel();
    _moveTimer = null;
    _microtaskScheduled = false;
    if (_pending.isEmpty) return;

    final slots = _pending.keys.toList()..sort();
    final tuples = <int>[];
    var moveOnly = true;
    for (final slot in slots) {
      final p = _pending[slot]!;
      if (p.phase != phaseMove) moveOnly = false;
      tuples
        ..add(slot)
        ..add(p.phase)
        ..add(p.x16)
        ..add(p.y16);
    }
    final target = _activeTarget;
    _pending.clear();
    _pendingEndSlotsMask = 0;
    _hasTransition = false;
    if (moveOnly) _lastMoveSentAt = _now();

    _hasSentActive = _active.isNotEmpty;
    if (_active.isEmpty) {
      _activeTarget = const NativeTouchTarget();
    }
    onSend({
      'kind': 'touch',
      't': tuples,
      ...target.toJson(),
    });
  }

  void dispose() => cancelAll();

  static int? _allocSlot(int mask) {
    for (var slot = 0; slot < maxContacts; slot++) {
      if ((mask & (1 << slot)) == 0) return slot;
    }
    return null;
  }

  void _scheduleImmediateFlush() {
    _moveTimer?.cancel();
    _moveTimer = null;
    if (_microtaskScheduled) return;
    _microtaskScheduled = true;
    scheduleMicrotask(() {
      if (!_microtaskScheduled) return;
      flush();
    });
  }

  void _scheduleFlush() {
    if (_hasTransition) {
      _scheduleImmediateFlush();
      return;
    }
    if (_microtaskScheduled) return;
    final now = _now();
    final last = _lastMoveSentAt;
    if (minMoveInterval <= Duration.zero ||
        last == null ||
        now.difference(last) >= minMoveInterval) {
      _scheduleImmediateFlush();
      return;
    }
    if (_moveTimer != null) return;
    final remaining = minMoveInterval - now.difference(last);
    _moveTimer = Timer(remaining, () {
      _moveTimer = null;
      if (_pending.isNotEmpty) flush();
    });
  }
}
