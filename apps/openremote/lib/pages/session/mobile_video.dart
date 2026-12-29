// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/widgets.dart';

/// Per viewer, not per build. Survives a temporary switch to a window, HDR,
/// or multi-screen. The viewer event stream already scopes events to [id].
class MobileVideoTarget {
  MobileVideoTarget(
    this.id, {
    this.onFallback,
    this.onReady,
    this.onUnavailable,
  });

  final String id;

  /// Fired only for Dart-side fallbacks (such as the 4s `deadline`) that do
  /// not originate from a native `native-display-unavailable` event.
  final void Function(String why)? onFallback;

  /// Fired whenever the active generation delivers its first native frame.
  final VoidCallback? onReady;

  /// Fired whenever the active generation falls back to the compatibility
  /// Flutter texture, whether reported natively or triggered by [deadline].
  final void Function(String why)? onUnavailable;
  int _generation = 0;
  bool _failed = false;
  _MobileVideoState? _owner;
  _MobileVideoState? _active;

  bool get failed => _failed;

  void receive(Map<String, Object?> event) {
    if (_failed || event['generation'] != _generation) return;
    switch (event['kind']) {
      case 'native-display-ready':
        _active?._ready();
      case 'native-display-detached':
        _active?._detached();
      case 'native-display-unavailable':
        final why = event['why'];
        _active?._fallback(
          why: why is String && why.isNotEmpty ? why : 'unavailable',
          fromNative: true,
        );
    }
  }

  /// Clears a previous failure and remounts the native surface with a fresh
  /// generation, without disconnecting the remote session.
  bool retry() {
    if (!_failed) return false;
    _failed = false;
    _owner?._retry();
    return true;
  }
}

/// Keep the bootstrap texture above the new output until the platform has
/// consumed a frame. A failed target stays off for this viewer until retried.
class MobileVideo extends StatefulWidget {
  /// Signals the root mobile app scaffold wrapper to stop painting an opaque
  /// theme background while an Android underlay [SurfaceView] hole is open.
  static final ValueNotifier<bool> underlayHole = ValueNotifier<bool>(false);

  MobileVideo({
    required this.target,
    required this.texture,
    required this.surface,
    this.onShownChanged,
    this.overlayCover,
  }) : super(key: ObjectKey(target));

  final MobileVideoTarget target;
  final Widget texture;
  final Widget Function(int generation) surface;
  final ValueChanged<bool>? onShownChanged;
  final Widget? overlayCover;

  @override
  State<MobileVideo> createState() => _MobileVideoState();
}

class _MobileVideoState extends State<MobileVideo> with WidgetsBindingObserver {
  Timer? _deadline;
  int _generation = 0;
  bool _shown = false;
  bool _resumed = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _resumed = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    final target = widget.target;
    target._owner = this;
    if (target._failed) return;
    _generation = ++target._generation;
    target._active = this;
    // Same initial output budget as the Android HDR surface. Static desktops
    // need no further frames once the first one has arrived.
    if (_resumed) _armDeadline();
  }

  void _retry() {
    if (!mounted) return;
    final target = widget.target;
    _deadline?.cancel();
    _deadline = null;
    _generation = ++target._generation;
    target._active = this;
    final wasShown = _shown;
    setState(() => _shown = false);
    if (wasShown) _notifyShown(false);
    if (_resumed) _armDeadline();
  }

  void _armDeadline() {
    _deadline?.cancel();
    // Covers PlatformView creation, keyframe roundtrip, codec reconfigure and
    // first rendered frame while the bootstrap texture keeps the picture up.
    _deadline = Timer(
      const Duration(milliseconds: 4000),
      () => _fallback(why: 'deadline', fromNative: false),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_resumed == resumed) return;
    _resumed = resumed;
    if (!resumed) {
      // Do not permanently lock out native display while backgrounded or
      // inactive (e.g. Android surfaceDestroyed or iOS app switcher).
      _deadline?.cancel();
      _deadline = null;
    } else if (!_shown &&
        !widget.target._failed &&
        widget.target._active == this) {
      _armDeadline();
    }
  }

  void _notifyShown(bool shown) {
    final cb = widget.onShownChanged;
    if (cb == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => cb(shown));
  }

  void _ready() {
    if (_shown || widget.target._active != this) return;
    _deadline?.cancel();
    _deadline = null;
    setState(() => _shown = true);
    widget.target.onReady?.call();
    _notifyShown(true);
  }

  void _detached() {
    if (widget.target._active != this) return;
    _deadline?.cancel();
    _deadline = null;
    if (_shown) {
      setState(() => _shown = false);
      _notifyShown(false);
    }
    if (_resumed) _armDeadline();
  }

  void _fallback({required String why, required bool fromNative}) {
    if (widget.target._active != this) return;
    _deadline?.cancel();
    _deadline = null;
    widget.target._active = null;
    final wasShown = _shown;
    setState(() {
      _shown = false;
      widget.target._failed = true;
    });
    if (!fromNative) widget.target.onFallback?.call(why);
    widget.target.onUnavailable?.call(why);
    if (wasShown) _notifyShown(false);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _deadline?.cancel();
    if (widget.target._owner == this) widget.target._owner = null;
    if (widget.target._active == this) widget.target._active = null;
    if (_shown) _notifyShown(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.target._failed) return widget.texture;
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        widget.surface(_generation),
        if (!_shown) widget.texture else ?widget.overlayCover,
      ],
    );
  }
}
