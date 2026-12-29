// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Input helpers: pointer, keys, soft keyboard, hardware events and stage gestures.
extension _SessionInput on _PhoneSessionPageState {
  // Input helpers ------------------------------------------------------------

  void _sendMove(Offset normalized) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('move', enabled);
    if (!enabled) return;
    final position = _sessionPointer(normalized);
    if (position != null) _viewer?.input({'kind': 'move', ...position});
  }

  void _resetRelativeMoveRemainder() => _relativeMoveAccumulator.reset();

  void _sendMoveRelative(double dx, double dy) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('move-relative', enabled);
    if (!enabled) return;
    final steps = _relativeMoveAccumulator.push(dx, dy);
    for (final step in steps) {
      _viewer?.moveRelative(step.dx, step.dy);
    }
  }

  Size _relativePointerReferenceSize(Rect base) {
    final target = _multiScreen.merged?.bounds.size ?? _videoSize;
    if (target != null && target.width > 0 && target.height > 0) {
      return target;
    }
    return base.size;
  }

  void _releaseCapturedButtons() {
    if (_capturedButtons == 0) return;
    for (final (bit, button) in const [
      (1, 0),
      (2, 1),
      (4, 2),
      (8, 3),
      (16, 4),
    ]) {
      if ((_capturedButtons & bit) != 0) {
        _sendButton(button, down: false, source: 'captured');
      }
    }
    _capturedButtons = 0;
  }

  Map<String, Object>? _sessionPointer(
    Offset normalized, {
    bool release = false,
  }) {
    final win = _remoteWindows.activeMobileStream;
    if (win != null) {
      return {
        'x': normalized.dx.clamp(0.0, 1.0),
        'y': normalized.dy.clamp(0.0, 1.0),
        'targetWindow': win.windowId,
        'windowEpoch': win.epoch,
      };
    }
    final layout = _multiScreen.merged;
    if (layout != null) {
      return layout.pointer(
        normalized,
        const Rect.fromLTWH(0, 0, 1, 1),
        release: release,
      );
    }
    return {
      'x': normalized.dx.clamp(0.0, 1.0),
      'y': normalized.dy.clamp(0.0, 1.0),
    };
  }

  void _sendButton(
    int button, {
    required bool down,
    Object source = 'stage',
    bool? relative,
    Offset? at,
  }) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('button', enabled);
    if (!enabled) return;
    final useAtPointer =
        (relative ?? (at == null && _useRelativeHostMouse)) &&
        _remoteWindows.activeMobileStream == null;
    final point = at ?? _m.cursor;
    final position = useAtPointer
        ? <String, Object>{
            'x': point.dx.clamp(0.0, 1.0),
            'y': point.dy.clamp(0.0, 1.0),
          }
        : _sessionPointer(point, release: !down);
    if (position == null) return;
    final holders = _heldButtons[button] ??= {};
    if (down) {
      if (!holders.add(source) || holders.length != 1) return;
    } else {
      if (!holders.remove(source) || holders.isNotEmpty) return;
      _heldButtons.remove(button);
    }
    _viewer?.input({
      'kind': 'click',
      ...position,
      'button': button,
      'down': down,
      if (useAtPointer) 'atPointer': true,
    });
  }

  void _sendTapClick(int button, {Offset? at, bool? relative}) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('click', enabled);
    if (!enabled) return;
    final useRelative = relative ?? (at == null && _useRelativeHostMouse);
    final p = at ?? _m.cursor;
    if (!useRelative) _sendMove(p);
    _sendButton(button, down: true, source: 'tap', at: p, relative: useRelative);
    _sendButton(button, down: false, source: 'tap', at: p, relative: useRelative);
  }

  void _sendWheel(int dx, int dy, {bool? relative}) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('wheel', enabled);
    if (!enabled) return;
    final cx = dx.clamp(-1200, 1200), cy = dy.clamp(-1200, 1200);
    if (cx == 0 && cy == 0) return;
    final useAtPointer =
        (relative ?? _useRelativeHostMouse) &&
        _remoteWindows.activeMobileStream == null;
    final position = useAtPointer
        ? <String, Object>{
            'x': _m.cursor.dx.clamp(0.0, 1.0),
            'y': _m.cursor.dy.clamp(0.0, 1.0),
          }
        : _sessionPointer(_m.cursor);
    if (position != null) {
      _viewer?.input({
        'kind': 'wheel',
        ...position,
        'dx': cx,
        'dy': cy,
        if (useAtPointer) 'atPointer': true,
      });
    }
  }

  void _sendWindowOrDesktopKey(String code, bool down) {
    final win = _remoteWindows.activeMobileStream;
    if (win != null) {
      _viewer?.input({
        'kind': 'key',
        'key': code,
        'down': down,
        'targetWindow': win.windowId,
        'windowEpoch': win.epoch,
      });
    } else {
      _viewer?.key(code, down);
    }
  }

  void _sendWindowOrDesktopText(String text) {
    final win = _remoteWindows.activeMobileStream;
    if (win != null) {
      _viewer?.input({
        'kind': 'text',
        'text': text,
        'targetWindow': win.windowId,
        'windowEpoch': win.epoch,
      });
    } else {
      _viewer?.text(text);
    }
  }

  void _holdKey(String code, bool down, Object source, {bool repeat = false}) {
    if (!_canControl) return;
    final holders = _heldKeys[code] ??= {};
    if (down) {
      if (!holders.add(source)) {
        if (repeat) _sendWindowOrDesktopKey(code, true);
        return;
      }
      if (holders.length != 1) return;
    } else {
      if (!holders.remove(source) || holders.isNotEmpty) return;
      _heldKeys.remove(code);
    }
    _sendWindowOrDesktopKey(code, down);
  }

  void _sendKeyTap(String code) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('key', enabled);
    if (!enabled) return;
    _holdKey(code, true, 'keyTap');
    _holdKey(code, false, 'keyTap');
    _releaseStickyModifiers();
  }

  void _sendCombo(List<String> codes) {
    final enabled = _canControl;
    _diagnostics?.inputAttempt('keyCombo', enabled);
    if (!enabled) return;
    for (final code in codes) {
      _holdKey(code, true, 'shortcut');
    }
    for (final code in codes.reversed) {
      _holdKey(code, false, 'shortcut');
    }
  }

  void _toggleStickyModifier(String code) {
    if (!_canControl) return;
    _setState(() {
      if (_stickyModifiers.remove(code)) {
        _holdKey(code, false, 'sticky');
      } else {
        _stickyModifiers.add(code);
        _holdKey(code, true, 'sticky');
      }
    });
  }

  void _releaseStickyModifiers() {
    if (_stickyModifiers.isEmpty) return;
    for (final code in _stickyModifiers) {
      _holdKey(code, false, 'sticky');
    }
    _setState(_stickyModifiers.clear);
  }

  void _releaseAllInput() {
    _nativeTouch.cancelAll();
    _heldButtons.clear();
    _heldKeys.clear();
    _hardwareButtons = 0;
    _capturedButtons = 0;
    _stickyModifiers.clear();
    _joystickKeys.clear();
    _vkLatched.clear();
    _touchDragging = false;
    _pointerDragging = false;
    _twoFingerTap.reset();
    _relativeMoveAccumulator.reset();
    _mobileKeyPipeline.reset();
    _viewer?.releaseAll();
  }

  // Soft keyboard text + IME bridge ------------------------------------------

  void _resetKeyboardSentinel() {
    _resettingKeyboard = true;
    _keyboardField.value = const TextEditingValue(
      text: _PhoneSessionPageState._sentinel,
      selection: TextSelection.collapsed(offset: 1),
    );
    _resettingKeyboard = false;
  }

  void _onKeyboardChanged() {
    if (_resettingKeyboard) return;
    final v = _keyboardField.value;
    // Wait for IME composition (e.g. Chinese Pinyin) to commit before sending.
    if (v.composing.isValid && !v.composing.isCollapsed) return;
    final raw = v.text;
    if (raw == _PhoneSessionPageState._sentinel) return;
    if (raw.isEmpty) {
      _sendKeyTap('Backspace');
      _resetKeyboardSentinel();
      return;
    }
    final added = raw.replaceAll(_PhoneSessionPageState._sentinel, '');
    if (added.isNotEmpty && _canControl) {
      if (_stickyModifiers.isNotEmpty && added.length == 1) {
        final code = _asciiToKeyCode(added);
        if (code != null) {
          _sendKeyTap(code);
        } else {
          _sendWindowOrDesktopText(added);
          _releaseStickyModifiers();
        }
      } else {
        _sendWindowOrDesktopText(added);
      }
    }
    _resetKeyboardSentinel();
  }

  static String? _asciiToKeyCode(String ch) {
    final c = ch.codeUnitAt(0);
    if (c >= 0x61 && c <= 0x7a) return 'Key${ch.toUpperCase()}';
    if (c >= 0x41 && c <= 0x5a) return 'Key$ch';
    if (c >= 0x30 && c <= 0x39) return 'Digit$ch';
    return switch (ch) {
      ' ' => 'Space',
      '-' => 'Minus',
      '=' => 'Equal',
      '[' => 'BracketLeft',
      ']' => 'BracketRight',
      '\\' => 'Backslash',
      ';' => 'Semicolon',
      "'" => 'Quote',
      ',' => 'Comma',
      '.' => 'Period',
      '/' => 'Slash',
      '`' => 'Backquote',
      _ => null,
    };
  }

  Rect _baseScreenRect(Rect viewport, double coveredHeight) {
    final mobileWin = _remoteWindows.activeMobileStream;
    final video = mobileWin?.effectiveCanvasSize ??
        _held?.pictureSize ??
        _multiScreen.merged?.bounds.size ??
        _videoSize;
    final aspect = (video != null && video.height > 0)
        ? video.width / video.height
        : 1.6;
    // Fit the image to the keyboard-free height, then clip it to the viewport.
    final fitHeight = viewport.height + coveredHeight;
    final w = viewport.width.clamp(0.0, fitHeight * aspect);
    final h = w / aspect;
    return Rect.fromCenter(center: viewport.center, width: w, height: h);
  }

  Rect _pictureAt(Rect base, double zoom, Offset pan, [Rect? stage]) {
    final w = base.width * zoom;
    final h = base.height * zoom;
    var cx = base.center.dx;
    var cy = base.center.dy;
    if (stage != null && !stage.isEmpty && zoom > 1.0) {
      final dxGap = stage.width - base.width;
      final tx = dxGap > 0.5 ? ((w - base.width) / dxGap).clamp(0.0, 1.0) : 1.0;
      cx = base.center.dx + (stage.center.dx - base.center.dx) * tx;
      final dyGap = stage.height - base.height;
      final ty = dyGap > 0.5 ? ((h - base.height) / dyGap).clamp(0.0, 1.0) : 1.0;
      cy = base.center.dy + (stage.center.dy - base.center.dy) * ty;
    }
    return Rect.fromCenter(center: Offset(cx, cy) + pan, width: w, height: h);
  }

  Offset _clampPan(
    Offset pan,
    Rect viewport,
    Rect base,
    double zoom, [
    Rect? stage,
  ]) {
    final picture = _pictureAt(base, zoom, Offset.zero, stage);
    final minDx = math.min(0.0, viewport.right - picture.right);
    final maxDx = math.max(0.0, viewport.left - picture.left);
    final minDy = math.min(0.0, viewport.bottom - picture.bottom);
    final maxDy = math.max(0.0, viewport.top - picture.top);
    return Offset(
      picture.width <= viewport.width ? 0 : pan.dx.clamp(minDx, maxDx),
      picture.height <= viewport.height ? 0 : pan.dy.clamp(minDy, maxDy),
    );
  }

  Offset _panToRevealCursor(Rect viewport, Rect base, [Rect? stage]) {
    final picture = _pictureAt(base, _zoom, _pan, stage);
    final position =
        picture.topLeft +
        Offset(_m.cursor.dx * picture.width, _m.cursor.dy * picture.height);
    final visible = viewport.deflate(
      24.0.clamp(0.0, viewport.size.shortestSide / 4),
    );
    final shift = Offset(
      position.dx.clamp(visible.left, visible.right) - position.dx,
      position.dy.clamp(visible.top, visible.bottom) - position.dy,
    );
    return _clampPan(_pan + shift, viewport, base, _zoom, stage);
  }

  Offset _stageToRemote(Offset localPos, Rect screen) {
    if (screen.isEmpty) return Offset.zero;
    double normalize(double offset, double extent) {
      // Hit testing excludes the trailing edge of the picture.
      if (offset > 0 && extent - offset <= 1) return 1.0;
      return (offset / extent).clamp(0.0, 1.0);
    }

    return Offset(
      normalize(localPos.dx - screen.left, screen.width),
      normalize(localPos.dy - screen.top, screen.height),
    );
  }

  void _moveCursorByPixels(
    Offset delta,
    Rect viewport,
    Rect base, [
    Rect? stage,
  ]) {
    if (base.isEmpty) return;
    const sensitivity = 1.4;
    if (_useRelativeHostMouse) {
      final ref = _relativePointerReferenceSize(base);
      final scaleX = ref.width / (base.width * _zoom);
      final scaleY = ref.height / (base.height * _zoom);
      _sendMoveRelative(
        delta.dx * sensitivity * scaleX,
        delta.dy * sensitivity * scaleY,
      );
      return;
    }
    _m.moveCursor(
      Offset(
        delta.dx * sensitivity / (base.width * _zoom),
        delta.dy * sensitivity / (base.height * _zoom),
      ),
    );
    final nextPan = _panToRevealCursor(viewport, base, stage);
    if (nextPan != _pan) _setState(() => _pan = nextPan);
    _sendMove(_m.cursor);
  }

  void _endPointerDrag() {
    if (!_pointerDragging) return;
    _pointerDragging = false;
    _relativeMoveAccumulator.reset();
    _sendButton(0, down: false);
  }

  void _togglePointerCapture() {
    _releaseAllInput();
    if (_immersiveMouse.toggleByShortcut() == false) {
      _showMouseLockHint(false);
    }
  }

  KeyEventResult _onHardwareKey(FocusNode _, KeyEvent event) {
    if (!_live ||
        !_canControl ||
        !_m.forwardHardware ||
        _sidePanel ||
        _bottomSheetOpen ||
        _modalOpen ||
        _inPip ||
        _keyboardFocus.hasFocus ||
        ModalRoute.of(context)?.isCurrent == false) {
      return KeyEventResult.ignored;
    }
    final code = remoteKeyCode(event.physicalKey);
    if (code == null) return KeyEventResult.ignored;
    _handleMobileKeyCode(
      code,
      down: event is! KeyUpEvent,
      repeat: event is KeyRepeatEvent,
    );
    return KeyEventResult.handled;
  }

  void _onNativeHardwareKey(Object? raw) {
    if (!_live ||
        !_canControl ||
        !_m.forwardHardware ||
        _sidePanel ||
        _bottomSheetOpen ||
        _modalOpen ||
        _inPip ||
        _keyboardFocus.hasFocus) {
      return;
    }
    if (raw is! Map) return;
    final code = raw['code'] as String?;
    final down = raw['down'] == true;
    final repeat = raw['repeat'] == true;
    if (code == null || code.isEmpty) return;
    _handleMobileKeyCode(code, down: down, repeat: repeat);
  }

  void _handleMobileKeyCode(
    String code, {
    required bool down,
    bool repeat = false,
  }) {
    final action = _mobileKeyPipeline.handle(
      code,
      down: down,
      repeat: repeat,
    );
    switch (action) {
      case MobileToggleImmersiveMouse():
        _togglePointerCapture();
      case MobileSendKey(code: final mapped, down: final isDown, repeat: final isRepeat):
        _holdKey(mapped, isDown, 'hardware', repeat: isRepeat);
      case MobileDropKey():
        break;
    }
  }

  void _onCapturedPointer(Object? raw) {
    if (!_live ||
        !_canControl ||
        !_m.forwardHardware ||
        !_mobileInput.immersiveMouse ||
        _immersiveMouse.shortcutPaused ||
        !_appForeground ||
        _inPip ||
        _sidePanel ||
        _bottomSheetOpen ||
        _modalOpen ||
        _assistPromptOpen ||
        _vkMenuOpen ||
        _vkEditing ||
        _vkLibraryOpen ||
        _keyboardFocus.hasFocus) {
      return;
    }
    if (raw is! Map) return;
    if (!_mouseSeenByPointer) {
      _mouseSeenByPointer = true;
      _syncMobileInputState();
    }
    final dx = (raw['dx'] as num?)?.toDouble() ?? 0.0;
    final dy = (raw['dy'] as num?)?.toDouble() ?? 0.0;
    if (dx != 0.0 || dy != 0.0) {
      if (_useRelativeHostMouse) {
        final s = _mobileInput.mouseSensitivity.clamp(
          MobileInputSettings.minSensitivity,
          MobileInputSettings.maxSensitivity,
        );
        _sendMoveRelative(dx * s, dy * s);
      } else {
        final base = _lastBaseRect;
        final viewport = _lastStageViewport;
        final screenSize = !base.isEmpty
            ? Size(base.width * _zoom, base.height * _zoom)
            : (_pictureRect != null && !_pictureRect!.isEmpty
                  ? _pictureRect!.size
                  : const Size(1280, 720));
        final next = applyRelativeMouseDelta(
          currentCursor: _m.cursor,
          deltaPx: Offset(dx, dy),
          screenSize: screenSize,
          sensitivity: _mobileInput.mouseSensitivity,
        );
        _m.cursor = next;
        if (!base.isEmpty && !viewport.isEmpty) {
          final nextPan = _panToRevealCursor(viewport, base, _lastStageRect);
          if (nextPan != _pan) _setState(() => _pan = nextPan);
        }
        _sendMove(next);
      }
    }

    final hscroll = (raw['hscroll'] as num?)?.toDouble() ?? 0.0;
    final vscroll = (raw['vscroll'] as num?)?.toDouble() ?? 0.0;
    if (hscroll != 0.0 || vscroll != 0.0) {
      _sendWheel((hscroll * 120).round(), (-vscroll * 120).round());
    }

    if (raw['button'] case final num btn) {
      final button = btn.toInt();
      if (button >= 0 && button <= 4) {
        final down = raw['down'] == true;
        final bit = 1 << button;
        _capturedButtons = down
            ? (_capturedButtons | bit)
            : (_capturedButtons & ~bit);
        _sendButton(button, down: down, source: 'captured');
      }
    } else if (raw['buttons'] case final num mask) {
      final now = mask.toInt();
      for (final (bit, button) in const [
        (1, 0),
        (2, 1),
        (4, 2),
        (8, 3),
        (16, 4),
      ]) {
        final wasPressed = (_capturedButtons & bit) != 0;
        final pressed = (now & bit) != 0;
        if (wasPressed != pressed) {
          _sendButton(button, down: pressed, source: 'captured');
        }
      }
      _capturedButtons = now;
    }
  }

  bool _acceptHardwareMouse(PointerEvent event) =>
      _live &&
      _canControl &&
      !_inPip &&
      !_sidePanel &&
      !_bottomSheetOpen &&
      !_modalOpen &&
      !_immersiveMouse.platformCaptured &&
      _m.forwardHardware &&
      (event.kind == PointerDeviceKind.mouse || event.kind == PointerDeviceKind.trackpad);

  void _updateHardwareMouse(PointerEvent event, Rect screen) {
    if (!_mouseSeenByPointer) {
      _mouseSeenByPointer = true;
      _syncMobileInputState();
    }
    final position = _stageToRemote(event.localPosition, screen);
    _m.cursor = position;
    _sendMove(position);
    final now = event.buttons;
    for (final (mask, button) in [
      (kPrimaryMouseButton, 0),
      (kMiddleMouseButton, 1),
      (kSecondaryMouseButton, 2),
      (kBackMouseButton, 3),
      (kForwardMouseButton, 4),
    ]) {
      final wasPressed = (_hardwareButtons & mask) != 0;
      final pressed = (now & mask) != 0;
      if (wasPressed != pressed) {
        _sendButton(button, down: pressed, source: 'hardware', relative: false);
      }
    }
    _hardwareButtons = now;
  }

  ({Offset normalized, NativeTouchTarget target})? _resolveNativeTouchPoint(
    Offset localPos,
    Rect screen, {
    bool release = false,
  }) {
    if (screen.isEmpty) return null;
    final normalized = _stageToRemote(localPos, screen);
    final win = _remoteWindows.activeMobileStream;
    if (win != null) {
      return (
        normalized: normalized,
        target: NativeTouchTarget(
          targetWindow: win.windowId,
          windowEpoch: win.epoch,
        ),
      );
    }
    final layout = _multiScreen.merged;
    if (layout != null) {
      final mapped = layout.pointer(
        normalized,
        const Rect.fromLTWH(0, 0, 1, 1),
        release: release,
      );
      if (mapped == null) return null;
      return (
        normalized: Offset(
          (mapped['x'] as num).toDouble(),
          (mapped['y'] as num).toDouble(),
        ),
        target: NativeTouchTarget(
          targetDisplay: mapped['targetDisplay'] as String?,
          multiScreenEpoch: (mapped['multiScreenEpoch'] as num?)?.toInt() ?? 0,
        ),
      );
    }
    return (normalized: normalized, target: const NativeTouchTarget());
  }

  static bool _isTouchPointer(PointerEvent event) =>
      event.kind == PointerDeviceKind.touch ||
      event.kind == PointerDeviceKind.stylus;

  void _onNativeTouchDown(PointerDownEvent event, Rect screen) {
    final point = _resolveNativeTouchPoint(event.localPosition, screen);
    if (point == null) return;
    _diagnostics?.inputAttempt('touch', true);
    _nativeTouch.handleDown(
      pointer: event.pointer,
      normalized: point.normalized,
      target: point.target,
    );
  }

  void _onNativeTouchMove(PointerMoveEvent event, Rect screen) {
    final point = _resolveNativeTouchPoint(
      event.localPosition,
      screen,
      release: true,
    );
    if (point == null) return;
    _nativeTouch.handleMove(
      pointer: event.pointer,
      normalized: point.normalized,
    );
  }

  void _onNativeTouchUp(
    PointerEvent event,
    Rect screen, {
    required bool cancel,
  }) {
    final point = _resolveNativeTouchPoint(
      event.localPosition,
      screen,
      release: true,
    );
    _nativeTouch.handleUp(
      pointer: event.pointer,
      normalized: point?.normalized ?? Offset.zero,
      cancel: cancel,
    );
  }

  bool get _canTapWithTwoFingers =>
      _canControl && !_inPip && !_sidePanel && !_nativeTouchActive;

  Widget _trackStageGestures(
    Widget child, {
    required bool holdDrag,
    required Rect screen,
    required ValueChanged<Offset> moveCursor,
  }) {
    return Listener(
      onPointerHover: (event) {
        if (_acceptHardwareMouse(event)) _updateHardwareMouse(event, screen);
      },
      onPointerMove: (event) {
        if (_acceptHardwareMouse(event)) {
          _updateHardwareMouse(event, screen);
        } else if (_isTouchPointer(event) &&
            (_nativeTouchActive || _nativeTouch.tracksPointer(event.pointer))) {
          if (_nativeTouchActive) {
            _onNativeTouchMove(event, screen);
          } else {
            _nativeTouch.cancelAll();
          }
        } else {
          _twoFingerTap.move(event);
        }
      },
      onPointerPanZoomStart: (event) {
        _trackpadRemainder = Offset.zero;
        if (_acceptHardwareMouse(event)) _updateHardwareMouse(event, screen);
      },
      onPointerPanZoomUpdate: (event) {
        if (!_acceptHardwareMouse(event)) return;
        final delta = _trackpadRemainder - event.panDelta;
        final dx = delta.dx.round(), dy = delta.dy.round();
        _trackpadRemainder = delta - Offset(dx.toDouble(), dy.toDouble());
        _sendWheel(dx, dy, relative: false);
      },
      onPointerPanZoomEnd: (_) => _trackpadRemainder = Offset.zero,
      onPointerSignal: (event) {
        if (event is PointerScrollEvent && _acceptHardwareMouse(event)) {
          _updateHardwareMouse(event, screen);
          _sendWheel(
            event.scrollDelta.dx.round(),
            event.scrollDelta.dy.round(),
            relative: false,
          );
        }
      },
      onPointerDown: (event) {
        if (_acceptHardwareMouse(event)) {
          _updateHardwareMouse(event, screen);
          return;
        }
        if (!_keyboardFocus.hasFocus) _hardwareFocus.requestFocus();
        if (_nativeTouchActive && _isTouchPointer(event)) {
          _onNativeTouchDown(event, screen);
          return;
        }
        final first = _stagePointers.isEmpty;
        if (first) {
          _stageHadMultiplePointers = false;
          _stageTouchOrigin = event.localPosition;
          if (!_m.touchMode) _relativeMoveAccumulator.reset();
        }
        if (_canTapWithTwoFingers) {
          _twoFingerTap.down(event, first: first);
        }
        _stagePointers.add(event.pointer);
        if (_stagePointers.length > 1) {
          _stageHadMultiplePointers = true;
          _endPointerDrag();
        }
      },
      onPointerUp: (event) {
        if (_acceptHardwareMouse(event)) {
          _updateHardwareMouse(event, screen);
          return;
        }
        if (_nativeTouch.tracksPointer(event.pointer)) {
          _onNativeTouchUp(event, screen, cancel: false);
          return;
        }
        if (!_stagePointers.remove(event.pointer)) return;
        if (_stagePointers.isEmpty && !_m.touchMode) {
          _relativeMoveAccumulator.reset();
        }
        final center = _twoFingerTap.up(event, last: _stagePointers.isEmpty);
        if (center == null || !_canTapWithTwoFingers || screen.isEmpty) return;
        if (_m.touchMode) {
          final p = _stageToRemote(center, screen);
          _m.cursor = p;
          _sendTapClick(2, at: p);
        } else {
          _sendTapClick(2);
        }
      },
      onPointerCancel: (event) {
        if (_nativeTouch.tracksPointer(event.pointer)) {
          _onNativeTouchUp(event, screen, cancel: true);
          return;
        }
        _stagePointers.remove(event.pointer);
        _twoFingerTap.reset();
        _relativeMoveAccumulator.reset();
        _endPointerDrag();
      },
      // Keep RawGestureDetector mounted so toggling holdDrag across the zoom
      // threshold never reparents the child ScaleGestureRecognizer mid-pinch.
      child: RawGestureDetector(
        gestures: holdDrag
            ? {
                LongPressGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      LongPressGestureRecognizer
                    >(
                      () => LongPressGestureRecognizer(
                        duration: const Duration(milliseconds: 300),
                      ),
                      (recognizer) => recognizer
                        ..supportedDevices = const {
                          PointerDeviceKind.touch,
                          PointerDeviceKind.stylus,
                        }
                        ..onLongPressStart = (details) {
                          if (!_canControl ||
                              _nativeTouchActive ||
                              _stageHadMultiplePointers) {
                            return;
                          }
                          _twoFingerTap.reset();
                          _relativeMoveAccumulator.reset();
                          _pointerDragging = true;
                          _pointerDragOffset = Offset.zero;
                          if (_m.touchMode) {
                            final p = _stageToRemote(
                              details.localPosition,
                              screen,
                            );
                            _m.cursor = p;
                            _sendMove(p);
                          }
                          _sendButton(0, down: true);
                          unawaited(HapticFeedback.selectionClick());
                        }
                        ..onLongPressMoveUpdate = (details) {
                          if (!_pointerDragging) return;
                          if (_m.touchMode) {
                            final p = _stageToRemote(
                              details.localPosition,
                              screen,
                            );
                            _m.cursor = p;
                            _sendMove(p);
                          } else {
                            final delta =
                                details.offsetFromOrigin - _pointerDragOffset;
                            _pointerDragOffset = details.offsetFromOrigin;
                            moveCursor(delta);
                          }
                        }
                        ..onLongPressEnd = (_) => _endPointerDrag(),
                    ),
              }
            : const {},
        child: child,
      ),
    );
  }
}
