// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'remote_screen.dart';

const _mouseButtons = [
  (kPrimaryButton, 0),
  (kMiddleMouseButton, 1),
  (kSecondaryButton, 2),
  (kBackMouseButton, 3),
  (kForwardMouseButton, 4),
];

/// Desktop keyboard hook, pointer, trackpad, clipboard chord, and SAS input
/// handling for [RemoteScreenState].
extension _RemoteScreenInput on RemoteScreenState {
  int _hardwareMods() {
    final k = HardwareKeyboard.instance;
    return (k.isControlPressed ? KeyMods.ctrl : 0) |
        (k.isAltPressed ? KeyMods.alt : 0) |
        (k.isShiftPressed ? KeyMods.shift : 0) |
        (k.isMetaPressed ? KeyMods.meta : 0);
  }

  String _pointerLockShortcutLabel() {
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final combo =
        _keyboard.local[LocalShortcut.togglePointerLock] ??
        LocalShortcut.togglePointerLock.byDefault;
    return combo.caps(mac: mac).join(mac ? '' : '+');
  }

  int? _currentViewId() => View.maybeOf(context)?.viewId;

  Rect? _pointerLockRect() {
    final box = _area.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.isEmpty) return null;
    final origin = box.localToGlobal(Offset.zero);
    return origin & box.size;
  }

  bool get _canLockPointer =>
      mounted &&
      _pointerLock.supported &&
      !widget.localCursor &&
      canControl &&
      _video != null &&
      !widget.pointerLockBlocked &&
      _routeCurrent &&
      !_scrollbarDragging &&
      widget.displays?.busy != true &&
      widget.remoteWindows?.mainPaused != true &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
          AppLifecycleState.resumed;

  void _syncPointerLockGuard() {
    if (!_pointerLock.locked && !_pointerLock.pending) return;
    if (widget.localCursor) {
      _pointerLock.unlock(reason: PointerLockReason.modeChanged);
    } else if (!_control) {
      _pointerLock.unlock(reason: PointerLockReason.viewOnly);
    } else if (_phase != RemotePhase.streaming || _video == null) {
      _pointerLock.unlock(reason: PointerLockReason.disconnected);
    } else if (widget.pointerLockBlocked ||
        !_routeCurrent ||
        _scrollbarDragging ||
        widget.displays?.busy == true ||
        widget.remoteWindows?.mainPaused == true) {
      _pointerLock.unlock(reason: PointerLockReason.overlay);
    }
  }

  void _showPointerLockNotice(PointerLockNotice notice) {
    _pointerLockNoticeTimer?.cancel();
    _setState(() => _pointerLockNotice = notice);
    _pointerLockNoticeTimer = Timer(const Duration(milliseconds: 2600), () {
      if (mounted) _setState(() => _pointerLockNotice = null);
    });
  }

  void _clearPointerLockNotice() {
    _pointerLockNoticeTimer?.cancel();
    _pointerLockNoticeTimer = null;
    if (_pointerLockNotice != null && mounted) {
      _setState(() => _pointerLockNotice = null);
    }
  }

  void _onLocalCursorChanged(bool local) {
    if (local) {
      _pointerLock.unlock(reason: PointerLockReason.modeChanged);
      _pointerLock.clearManualUnlock();
      _clearPointerLockNotice();
    } else {
      _pointerLock.clearManualUnlock();
      if (_canLockPointer) {
        _showPointerLockNotice(PointerLockNotice.ready);
      }
    }
  }

  void _releasePointerButtons() {
    if (_buttons == 0) return;
    final viewer = _viewer;
    final held = _buttons;
    _buttons = 0;
    if (viewer == null || !_control) return;
    for (final (flag, button) in _mouseButtons) {
      if (held & flag != 0) {
        viewer.click(0, 0, button, false, atPointer: true);
      }
    }
  }

  void _onPointerLockTransition(bool locked, PointerLockReason reason) {
    if (!mounted) return;
    if (locked) {
      _showPointerLockNotice(PointerLockNotice.locked);
    } else {
      _releasePointerButtons();
      if (reason == PointerLockReason.manual) {
        _showPointerLockNotice(PointerLockNotice.unlocked);
      } else {
        _clearPointerLockNotice();
      }
    }
  }

  Future<bool> _acquirePointerLock({int swallowButtons = 0}) {
    if (!_canLockPointer) return Future.value(false);
    return _pointerLock.lock(
      viewId: _currentViewId(),
      rect: _pointerLockRect(),
      swallowButtons: swallowButtons,
    );
  }

  void _togglePointerLock() {
    if (!_pointerLock.supported || widget.localCursor) return;
    if (_pointerLock.locked || _pointerLock.pending) {
      _pointerLock.unlock(reason: PointerLockReason.manual);
    } else if (_canLockPointer) {
      _initialFocusDone = true;
      if (!_focus.hasFocus) _focus.requestFocus();
      unawaited(_acquirePointerLock());
    }
  }

  void _releaseKeys() {
    _keys.reset();
    _buttons = 0;
    _clipboardKeys.clear();
    _pointerLock.clearSwallowedButtons();
    _nativeTouch.cancelAll();
    _viewer?.releaseAll();
  }

  void _setHostNativeTouch(bool supported) {
    if (_hostNativeTouch == supported) return;
    _hostNativeTouch = supported;
    if (!supported) _nativeTouch.cancelAll();
    widget.onHostNativeTouchChanged?.call(supported);
  }

  bool get _nativeTouchActive =>
      defaultTargetPlatform == TargetPlatform.windows &&
      widget.nativeTouch &&
      _hostNativeTouch &&
      _canUsePointer &&
      !widget.pointerLockBlocked &&
      _routeCurrent &&
      !_scrollbarDragging &&
      widget.remoteWindows?.mainPaused != true &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
          AppLifecycleState.resumed;

  void _syncNativeTouchGuard() {
    if (!_nativeTouchActive && _nativeTouch.hasActive) {
      _nativeTouch.cancelAll();
    }
  }

  bool get _clipboardActive =>
      mounted &&
      canControl &&
      widget.displays?.busy != true &&
      _focus.hasFocus &&
      (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
          AppLifecycleState.resumed;

  void _showClipboardNotice() {
    _clipboardNoticeTimer?.cancel();
    _setState(() => _clipboardNotice = true);
    _clipboardNoticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) _setState(() => _clipboardNotice = false);
    });
  }

  /// New exceptions apply to a running hook: take the keys again.
  void _onKeyboardSettings() {
    if (!_hooked && _hookStart == null) return;
    _stopHook();
    _updateHook();
  }

  bool get _wantsHook =>
      mounted &&
      widget.sendShortcuts &&
      _control &&
      _viewer != null &&
      _video != null &&
      _focus.hasFocus;

  /// Takes or lets go of system shortcuts as the conditions change.
  void _updateHook() {
    if (!ORKeyboardHook.supported) return;
    if (!_wantsHook) {
      if (_hooked || _hookStart != null) {
        _stopHook();
        _releaseKeys();
      }
      return;
    }
    if (_hooked || _hookStart != null) return;
    _hookEvents ??= ORKeyboardHook.events.listen(_onHookEvent);
    final start = _hookStart = ORKeyboardHook.start(
      exceptions: [for (final e in _keyboard.exceptions) e.toNative()],
    );
    unawaited(
      start.then((result) {
        if (_hookStart != start) return;
        _hookStart = null;
        if (result == 'ok') {
          _hooked = true;
        } else if (_wantsHook && result != 'unsupported') {
          widget.onHookUnavailable?.call(result);
        }
      }),
    );
  }

  void _stopHook() {
    if (!_hooked && _hookStart == null) return;
    _hooked = false;
    // Stop even if the platform has yet to reply to the start request.
    _hookStart = null;
    unawaited(ORKeyboardHook.stop());
  }

  void _onHookEvent(Map<String, Object?> e) {
    if (!_hooked) return;
    switch (e['kind']) {
      case 'key':
        final code = e['code'];
        if (_wantsHook && code is String) {
          _onKey(
            code,
            down: e['down'] == true,
            repeat: e['repeat'] == true,
            systemMods: (e['mods'] as num?)?.toInt() ?? 0,
          );
        }
      case 'active':
        if (e['active'] != true) {
          _pointerLock.unlock(reason: PointerLockReason.focusLost);
          _releaseKeys();
        }
    }
  }

  bool get _showsActualSize => widget.actualSize && _screens == null && _tile == null;

  // One decoded pixel per local physical pixel. The desktop can be larger
  // than the received video (e.g. an 8K virtual display streaming at 4K).
  Rect _actualPicture(Size pixels, Size box) {
    final density = View.of(context).devicePixelRatio;
    final room = box * density;
    double place(double length, double available, double corner) =>
        (length <= available ? (available - length) / 2 : corner).roundToDouble() / density;
    return Rect.fromLTWH(
      place(pixels.width, room.width, _corner.dx),
      place(pixels.height, room.height, _corner.dy),
      pixels.width / density,
      pixels.height / density,
    );
  }

  void _layoutPicture(Size window) {
    _box = window;
    final pixels = _held?.pictureSize ?? _video;
    if (!_showsActualSize || pixels == null || pixels.isEmpty ||
        widget.remoteWindows?.mainPaused == true) {
      _minCorner = Offset.zero;
      return;
    }
    final density = View.of(context).devicePixelRatio;
    _box = ActualSizeScrollbar.viewport(window, pixels / density);
    final room = _box * density;
    _minCorner = Offset(
      math.min(0.0, (room.width - pixels.width).floorToDouble()),
      math.min(0.0, (room.height - pixels.height).floorToDouble()),
    );
    // A previous offset must not come back after the picture fits again.
    _corner = _clampCorner(_corner);
  }

  Offset _clampCorner(Offset value) => Offset(
    value.dx.clamp(_minCorner.dx, 0.0),
    value.dy.clamp(_minCorner.dy, 0.0),
  );

  void _scrollActualAxis(Axis axis, double progress) {
    final next = axis == Axis.horizontal
        ? Offset((_minCorner.dx * progress).roundToDouble(), _corner.dy)
        : Offset(_corner.dx, (_minCorner.dy * progress).roundToDouble());
    if (next != _corner) _setState(() => _corner = next);
  }

  void _setScrollbarDragging(bool dragging) {
    if (!mounted || _scrollbarDragging == dragging) return;
    if (dragging) {
      _pointerLock.unlock(reason: PointerLockReason.overlay);
      _nativeTouch.cancelAll();
    }
    _setState(() => _scrollbarDragging = dragging);
  }

  Rect _picture(Size box) {
    final v = _held?.pictureSize ?? widget.multiScreen?.merged?.bounds.size ?? widget.multiScreen?.mainTile?.bounds.size ?? _video;
    if (v == null || v.isEmpty) return Offset.zero & box;
    if (_showsActualSize) return _actualPicture(v, box);
    final scale = (box.width / v.width) < (box.height / v.height)
        ? box.width / v.width
        : box.height / v.height;
    final size = Size(v.width * scale, v.height * scale);
    final rect = Alignment.center.inscribe(size, Offset.zero & box);
    if (!_usesMacNativeVideo(_held?.viewer ?? _viewer) ||
        (_held == null && widget.multiScreen?.split == true)) {
      return rect;
    }
    // Flutter clips the platform view to this rect. Share the pixel-aligned
    // layout with pointer mapping so the clip and the picture move together.
    final density = View.of(context).devicePixelRatio;
    final wide = v.width >= v.height;
    final longEdge = ((wide ? size.width : size.height) * density).round();
    final shortEdge = (longEdge * (wide ? v.height / v.width : v.width / v.height)).round();
    final width = wide ? longEdge : shortEdge;
    final height = wide ? shortEdge : longEdge;
    if (width == 0 || height == 0) return rect;
    return Rect.fromLTWH(
      (rect.center.dx * density - width / 2).round() / density,
      (rect.center.dy * density - height / 2).round() / density,
      width / density,
      height / density,
    );
  }

  (double, double) _normalized(Offset local, Size box) {
    final r = _picture(box);
    final x = ((local.dx - r.left) / r.width).clamp(0.0, 1.0);
    final y = ((local.dy - r.top) / r.height).clamp(0.0, 1.0);
    return (x, y);
  }

  Map<String, Object>? _pointerCoordinates(
    Offset point, {
    bool release = false,
  }) {
    final layout = widget.multiScreen?.merged;
    if (layout != null) {
      return layout.pointer(point, _picture(_box), release: release);
    }
    final (x, y) = _normalized(point, _box);
    final tile = widget.multiScreen?.mainTile;
    return {'x': x, 'y': y, if (tile!=null) ...{
      'targetDisplay':tile.id,'multiScreenEpoch':widget.multiScreen!.epoch,
    }};
  }

  bool get _canUsePointer =>
      _control &&
      widget.displays?.busy != true &&
      _video != null;

  (Offset, NativeTouchTarget)? _desktopTouchDownPoint(Offset local) {
    final picture = _picture(_box);
    if (picture.isEmpty) return null;
    final layout = widget.multiScreen?.merged;
    if (layout != null) {
      final pos = layout.pointer(local, picture, release: false);
      if (pos == null) return null;
      return (
        Offset((pos['x'] as num).toDouble(), (pos['y'] as num).toDouble()),
        NativeTouchTarget(
          targetDisplay: pos['targetDisplay'] as String?,
          multiScreenEpoch: (pos['multiScreenEpoch'] as num?)?.toInt() ?? 0,
        ),
      );
    }
    if (!picture.contains(local)) return null;
    final (x, y) = _normalized(local, _box);
    final tile = widget.multiScreen?.mainTile;
    return (
      Offset(x, y),
      tile != null
          ? NativeTouchTarget(
              targetDisplay: tile.id,
              multiScreenEpoch: widget.multiScreen!.epoch,
            )
          : const NativeTouchTarget(),
    );
  }

  Offset _desktopTouchActivePoint(Offset local) {
    final picture = _picture(_box);
    final layout = widget.multiScreen?.merged;
    if (layout != null && !picture.isEmpty) {
      final targetDisplay = _nativeTouch.activeTarget.targetDisplay;
      if (targetDisplay != null && targetDisplay.isNotEmpty) {
        for (final tile in layout.tiles) {
          if (tile.id == targetDisplay) {
            final rect = layout.rectFor(tile, picture);
            if (!rect.isEmpty) {
              return Offset(
                ((local.dx - rect.left) / rect.width).clamp(0.0, 1.0),
                ((local.dy - rect.top) / rect.height).clamp(0.0, 1.0),
              );
            }
            break;
          }
        }
      }
      final pos = layout.pointer(local, picture, release: true);
      if (pos != null) {
        return Offset(
          (pos['x'] as num).toDouble(),
          (pos['y'] as num).toDouble(),
        );
      }
    }
    final (x, y) = _normalized(local, _box);
    return Offset(x, y);
  }

  void _handleDesktopTouch(PointerEvent e) {
    if (e is PointerHoverEvent) return;
    if (e is PointerDownEvent) {
      if (!_nativeTouchActive) {
        _nativeTouch.cancelAll();
        return;
      }
      if (_pointerLock.locked || _pointerLock.pending) {
        _pointerLock.unlock(reason: PointerLockReason.modeChanged);
      }
      final hit = _desktopTouchDownPoint(e.localPosition);
      if (hit == null) return;
      _initialFocusDone = true;
      if (!_focus.hasFocus) _focus.requestFocus();
      _nativeTouch.handleDown(
        pointer: e.pointer,
        normalized: hit.$1,
        target: hit.$2,
      );
      return;
    }
    if (!_nativeTouch.tracksPointer(e.pointer)) return;
    if (!_nativeTouchActive) {
      _nativeTouch.cancelAll();
      return;
    }
    final pt = _desktopTouchActivePoint(e.localPosition);
    if (e is PointerMoveEvent) {
      _nativeTouch.handleMove(pointer: e.pointer, normalized: pt);
    } else if (e is PointerUpEvent || e is PointerCancelEvent) {
      _nativeTouch.handleUp(
        pointer: e.pointer,
        normalized: pt,
        cancel: e is PointerCancelEvent,
      );
    }
  }

  void _pointer(PointerEvent e) {
    if (e.kind == PointerDeviceKind.touch &&
        (_nativeTouchActive || _nativeTouch.tracksPointer(e.pointer))) {
      _handleDesktopTouch(e);
      return;
    }
    if (_scrollbarDragging && _buttons == 0) return;
    final viewer = _viewer;
    if (viewer == null || !_canUsePointer) return;
    _last = e.localPosition;
    // Desktop 被控端鼠标: capture the pointer into the viewport and stream
    // native relative deltas; clicks/wheels happen at the host's live cursor.
    if (!widget.localCursor && _pointerLock.supported) {
      final now = e is PointerUpEvent || e is PointerCancelEvent ? 0 : e.buttons;
      if (!_pointerLock.locked) {
        if (e is PointerDownEvent) {
          if (_canLockPointer && !_pointerLock.pending) {
            _initialFocusDone = true;
            if (!_focus.hasFocus) _focus.requestFocus();
            unawaited(_acquirePointerLock(swallowButtons: e.buttons));
          }
          return;
        }
        if (e is PointerUpEvent || e is PointerCancelEvent) {
          for (final (flag, button) in _mouseButtons) {
            if (_pointerLock.consumeSwallowedButton(flag, down: false)) continue;
            if (_buttons & flag != 0) {
              viewer.click(0, 0, button, false, atPointer: true);
              _buttons &= ~flag;
            }
          }
        }
        return;
      }
      final changed = now ^ _buttons;
      for (final (flag, button) in _mouseButtons) {
        final down = now & flag != 0;
        if (_pointerLock.consumeSwallowedButton(flag, down: down)) continue;
        if (changed & flag == 0) continue;
        if (down && e is! PointerDownEvent) continue;
        viewer.click(0, 0, button, down, atPointer: true);
        _buttons ^= flag;
      }
      return;
    }
    if (e is PointerMoveEvent || e is PointerHoverEvent) {
      final position = _pointerCoordinates(_last);
      if (position != null) viewer.input({'kind': 'move', ...position});
    }
    final now = e is PointerUpEvent || e is PointerCancelEvent ? 0 : e.buttons;
    final changed = now ^ _buttons;
    for (final (flag, button) in _mouseButtons) {
      if (changed & flag == 0) continue;
      final down = now & flag != 0;
      // A move into a tile after a press in a gap must remain a hover.
      if (down && e is! PointerDownEvent) continue;
      final position = _pointerCoordinates(_last, release: !down);
      if (position != null) {
        viewer.input({
          'kind': 'click',
          ...position,
          'button': button,
          'down': down,
        });
        _buttons ^= flag;
      }
    }
  }

  void _scroll(PointerSignalEvent e) {
    if (_scrollbarDragging || !_canUsePointer || e is! PointerScrollEvent) return;
    _wheelAt(
      e.localPosition,
      e.scrollDelta.dx.round(),
      e.scrollDelta.dy.round(),
    );
  }

  void _pan(PointerPanZoomUpdateEvent e) {
    if (_scrollbarDragging || !_canUsePointer) return;
    _wheelAt(_last, (-e.panDelta.dx).round(), (-e.panDelta.dy).round());
  }

  void _wheelAt(Offset point, int dx, int dy) {
    if (dx == 0 && dy == 0) return;
    if (!widget.localCursor && _pointerLock.supported) {
      if (!_pointerLock.locked) return;
      _viewer?.wheel(
        0,
        0,
        dx.clamp(-1200, 1200),
        dy.clamp(-1200, 1200),
        atPointer: true,
      );
      return;
    }
    final position = _pointerCoordinates(point);
    if (position == null) return;
    _viewer?.input({
      'kind': 'wheel',
      ...position,
      'dx': dx.clamp(-1200, 1200),
      'dy': dy.clamp(-1200, 1200),
    });
  }

  KeyEventResult _key(FocusNode node, KeyEvent e) {
    final code = remoteKeyCode(e.physicalKey);
    // The desktop hook receives the real press and release. macOS can also
    // deliver synthesized Flutter events when the Caps Lock state changes.
    if (code == 'CapsLock' && ORKeyboardHook.supported && defaultTargetPlatform != TargetPlatform.linux) {
      return KeyEventResult.ignored;
    }
    if (code == null) {
      return _control && _viewer != null
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    return _onKey(
          code,
          down: e is! KeyUpEvent,
          repeat: e is KeyRepeatEvent,
          systemMods: _hardwareMods(),
        )
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// A key from Flutter or the native hook: this side's shortcut, an
  /// exception, or mapped and sent. Returns false to leave it to this side.
  bool _onKey(
    String code, {
    required bool down,
    bool repeat = false,
    int systemMods = 0,
  }) {
    final viewer = _viewer;
    _keys.hostOs = widget.target.platform;
    final action = _keys.handle(
      code,
      down: down,
      repeat: repeat,
      passthrough: _hooked,
      systemMods: systemMods,
    );
    switch (action) {
      case RunLocal(:final shortcut):
        if (shortcut == LocalShortcut.togglePointerLock) {
          _togglePointerLock();
          return true;
        }
        widget.onLocalShortcut?.call(shortcut);
        return true;
      case DropKey():
        return true;
      case KeepLocal():
        return false;
      case SendKey(:final code, :final down):
        // 观看模式: only this side's shortcuts do anything.
        if (viewer == null || !_control || widget.displays?.busy == true) {
          return false;
        }
        if (_clipboardKeys.contains(code)) {
          if (!down) _clipboardKeys.remove(code);
          return true;
        }
        final clipboard = _clipboard;
        if (clipboard != null &&
            clipboard.allowed &&
            _clipboardActive &&
            _keys.remoteCommandHeld &&
            down &&
            !repeat &&
            _keys.mods & (KeyMods.shift | KeyMods.alt) == 0) {
          if (code == 'KeyV') {
            _clipboardKeys.add(code);
            unawaited(
              clipboard.pasteToRemote(() => _clipboardChord(viewer, code)).then(
                (ok) {
                  if (!ok && _clipboardActive && viewer == _viewer) {
                    _showClipboardNotice();
                  }
                },
              ),
            );
            return true;
          }
          if ((code == 'KeyC' || code == 'KeyX') && !clipboard.rich) {
            _clipboardKeys.add(code);
            unawaited(
              clipboard.copyFromSelection(() => _clipboardChord(viewer, code)),
            );
            return true;
          }
        }
        viewer.key(code, down);
        return true;
    }
  }

  void _clipboardChord(ORRemoteViewer viewer, String code) {
    if (!_clipboardActive || viewer != _viewer) return;
    final modifier = widget.target.platform == 'macos'
        ? 'MetaLeft'
        : 'ControlLeft';
    final held = _keys.remoteCommandHeld;
    if (!held) viewer.key(modifier, true);
    viewer.key(code, true);
    viewer.key(code, false);
    if (!held) viewer.key(modifier, false);
  }
}
