// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Computes the viewport insets to avoid physical screen cutouts (Dynamic Island,
/// notch, punch-hole) on left, right, and top edges. When [physicalCutout] is
/// provided (iOS single-side cutout query), only the actual cutout side is
/// inset so the opposite rounded edge is never wasted. Bottom home-indicator /
/// gesture-bar insets are excluded. Returns [EdgeInsets.zero] when
/// [avoidObstructions] is off.
@visibleForTesting
EdgeInsets sessionObstructionInsets({
  required EdgeInsets padding,
  required EdgeInsets viewPadding,
  required bool landscape,
  required bool avoidObstructions,
  EdgeInsets? physicalCutout,
}) {
  if (!avoidObstructions) return EdgeInsets.zero;
  if (physicalCutout != null) {
    return EdgeInsets.fromLTRB(
      physicalCutout.left,
      physicalCutout.top,
      physicalCutout.right,
      0,
    );
  }
  final left = math.max(viewPadding.left, padding.left);
  final right = math.max(viewPadding.right, padding.right);
  final top = math.max(viewPadding.top, padding.top);
  return EdgeInsets.fromLTRB(left, top, right, 0);
}

/// Layout of the session: dock, side panel, stage and remote picture.
extension _SessionStage on _PhoneSessionPageState {
  RemoteStats get _hudStats {
    final activeWin = _remoteWindows.activeMobileStream;
    if (activeWin == null) return _stats;
    return mergeWindowHudStats(
      _stats,
      activeWin,
      _remoteWindows.stats[activeWin.slot],
    );
  }

  Widget _body(BuildContext context, bool landscape) {
    final s = S.of(context);
    final media = MediaQuery.of(context);
    final pad = media.padding;
    final viewPad = media.viewPadding;
    final rawSafe = EdgeInsets.fromLTRB(
      math.max(viewPad.left, pad.left),
      math.max(viewPad.top, pad.top),
      math.max(viewPad.right, pad.right),
      math.max(viewPad.bottom, pad.bottom),
    );
    final physicalSafe = _iosPhysicalCutout;
    final viewportInset = sessionObstructionInsets(
      padding: pad,
      viewPadding: viewPad,
      landscape: landscape,
      avoidObstructions: _m.avoidObstructions,
      physicalCutout: physicalSafe,
    );
    // Keep landscape right dock and side panel clear of any right-side cutout;
    // when the physical cutout is on the opposite side, flush the edge-docked
    // bar directly to 0.0 just like Android.
    final effectiveLeftSafe =
        physicalSafe != null ? physicalSafe.left : rawSafe.left;
    final effectiveTopSafe =
        physicalSafe != null
            ? (landscape ? 0.0 : physicalSafe.top)
            : (landscape ? 0.0 : rawSafe.top);
    final effectiveRightSafe =
        physicalSafe != null ? physicalSafe.right : rawSafe.right;
    final dockRight = landscape ? effectiveRightSafe : 0.0;
    final dockTop = landscape ? effectiveTopSafe : 0.0;
    // Floating top-corner UI (editor bar, notices) needs ~20 pt horizontal
    // corner clearance on curved-corner phones in landscape while edge-docked
    // chrome (right dock, left vk-pill) stays flush at 0.0 on the non-cutout
    // side. Keep the translucent stats HUD tightly tucked into the top-left
    // corner (flush with any left physical cutout, 12 pt on curved landscape
    // non-cutout side, 4 pt on portrait / flat screens).
    final hasSideCutout = rawSafe.left > 0 || rawSafe.right > 0;
    final cornerSafe = landscape && hasSideCutout ? 20.0 : 0.0;
    final statsInset = EdgeInsets.only(
      left: effectiveLeftSafe > 0
          ? effectiveLeftSafe
          : (landscape && hasSideCutout ? 12.0 : ORSpace.xs),
      top: effectiveTopSafe + ORSpace.xs,
    );
    final keyboardInset = media.viewInsets.bottom;
    final controlsEnabled = _controlAllowed;
    final showShortcutKeys = controlsEnabled && _keyboardFocus.hasFocus && keyboardInset > 0;
    // The portrait dock loses its bottom safe-area padding above the keyboard.
    final coveredDockPadding = !landscape
        ? (media.viewPadding.bottom - pad.bottom).clamp(0.0, keyboardInset)
        : 0.0;
    final coveredHeight =
        keyboardInset - coveredDockPadding + (showShortcutKeys ? _ShortcutKeys.height : 0.0);

    final showAllItem = ORDockItem(
      icon: AppIcons.gridView,
      label: s.showAllWindows,
      onTap: controlsEnabled
          ? () {
              if (_live) {
                _sendCombo(
                  _remoteIsMac ? const ['ControlLeft', 'ArrowUp'] : const ['MetaLeft', 'Tab'],
                );
              } else {
                _showHint(_remoteIsMac ? 'Ctrl + ↑' : 'Win + Tab');
              }
            }
          : null,
    );
    final showDesktopItem = ORDockItem(
      icon: AppIcons.desktop,
      label: s.showDesktop,
      onTap: controlsEnabled
          ? () {
              if (_live) {
                _sendCombo(_remoteIsMac ? const ['F11'] : const ['MetaLeft', 'KeyD']);
              } else {
                _showHint(_remoteIsMac ? 'F11' : 'Win + D');
              }
            }
          : null,
    );
    final keyboardItem = ORDockItem(
      icon: AppIcons.keyboardAlt,
      label: s.keyboard,
      active: controlsEnabled && _keyboardFocus.hasFocus,
      onTap: controlsEnabled
          ? () {
              if (_keyboardFocus.hasFocus) {
                _keyboardFocus.unfocus();
              } else {
                _resetKeyboardSentinel();
                _keyboardFocus.requestFocus();
              }
            }
          : null,
    );
    final opsItem = ORDockItem(
      icon: AppIcons.tune,
      label: s.operations,
      active: _sidePanel,
      onTap: () {
        if (_sidePanel) {
          _closeSidePanel();
        } else {
          _openOperations(context);
        }
      },
    );

    final hideItem = ORDockItem(
      icon: landscape ? AppIcons.doubleArrowRight : AppIcons.doubleArrowDown,
      label: s.hideToolbar,
      onTap: () => _setToolbarShown(false),
    );
    final dockItems = landscape
        ? [opsItem, keyboardItem, showDesktopItem, showAllItem, hideItem]
        : [showAllItem, showDesktopItem, keyboardItem, opsItem, hideItem];
    // Use the full landscape height when typing so square cells keep their size.
    final tabletRail = !_lockPortraitOnExit && media.size.width >= 600;
    final dockHeight = (media.size.shortestSide - dockTop).clamp(
      tabletRail ? 56.0 * dockItems.length : 220.0,
      tabletRail ? 68.0 * dockItems.length : double.infinity,
    );
    final dockWidth = landscape ? dockHeight / dockItems.length : 0.0;
    final pending = _live && !_sessionReady && !_recoveringPicture && !_inPip;
    final visible = pending || _toolbarVisible;
    final sideRight = dockRight + (visible ? dockWidth : 0.0);
    // The dock floats on tablets, so the panel floats beside it.
    final panelGap = media.size.shortestSide >= 600 ? ORSpace.md : 0.0;
    final items = pending
        ? [for (final item in dockItems) ORDockItem(icon: item.icon, label: item.label)]
        : dockItems;
    final sessionDock = ORSessionDock(
      axis: landscape ? Axis.vertical : Axis.horizontal,
      items: items,
    );
    final stage = Focus(
      focusNode: _hardwareFocus,
      autofocus: true,
      onKeyEvent: _onHardwareKey,
      child: Builder(
        builder: (context) => _stage(
          context,
          viewportInset: viewportInset,
          overlayInset: EdgeInsets.fromLTRB(
            math.max(effectiveLeftSafe, cornerSafe),
            effectiveTopSafe,
            landscape
                ? math.max(sideRight, cornerSafe)
                : math.max(effectiveRightSafe, cornerSafe),
            0,
          ),
          statsInset: statsInset,
          keysInset: landscape
              ? EdgeInsets.fromLTRB(
                  effectiveLeftSafe,
                  effectiveTopSafe,
                  dockRight + dockWidth,
                  0,
                )
              : EdgeInsets.fromLTRB(
                  effectiveLeftSafe,
                  effectiveTopSafe,
                  effectiveRightSafe,
                  0,
                ),
          handleInset: EdgeInsets.fromLTRB(
            effectiveLeftSafe,
            effectiveTopSafe,
            dockRight,
            0,
          ),
          toolbarVisible: visible,
          showShortcutKeys: showShortcutKeys,
          coveredHeight: coveredHeight,
        ),
      ),
    );
    // The dock floats over the picture and slides away when hidden.
    Widget sliding(Widget child, Offset hidden) => IgnorePointer(
      ignoring: pending || !visible,
      child: ORBlurOpacityScope(
        opacity: visible ? 1.0 : 0.0,
        child: AnimatedSlide(
          duration: ORMotion.normal,
          curve: ORMotion.standard,
          offset: visible ? Offset.zero : hidden,
          child: AnimatedOpacity(
            duration: ORMotion.normal,
            opacity: visible ? 1 : 0,
            child: child,
          ),
        ),
      ),
    );
    final devices = _peripherals.value;
    return Stack(
      children: [
        Positioned.fill(
          child: landscape
              ? stage
              : Column(
                  children: [
                    Expanded(child: stage),
                    ColoredBox(
                      color: Colors.black,
                      child: ClipRect(
                        child: sliding(sessionDock, const Offset(0, 1.1)),
                      ),
                    ),
                  ],
                ),
        ),
        if (_mouseLockHintTimer?.isActive == true && !_inPip)
          Positioned(
            // Keep the adjacent panel and dock animations mounted on expiry.
            key: const ValueKey('mouse-lock-overlay'),
            top: rawSafe.top + 8,
            left: rawSafe.left + 12,
            right: (landscape ? sideRight : rawSafe.right) + 12,
            child: IgnorePointer(
              child: Center(
                child: Semantics(
                  liveRegion: true,
                  child: SessionCardSurface(
                    key: const ValueKey('pointer-capture-hint'),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _lastAnnouncedLock ? Icons.mouse_outlined : Icons.lock_open_rounded,
                          size: 14,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            _lastAnnouncedLock ? s.mouseLocked : s.mouseUnlocked,
                            style: context.or.text.body.copyWith(
                              fontSize: 12,
                              height: 1.33,
                              fontWeight: FontWeight.w500,
                              color: Colors.white,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          )
        else if (!_lockPortraitOnExit &&
            _hasPeripherals &&
            !_immersiveMouse.canToggle &&
            !_hintDismissed &&
            !_inPip)
          Positioned(
            key: const ValueKey('peripheral-names-overlay'),
            top: rawSafe.top + 8,
            left: 48,
            right: 48,
            child: Center(
              child: ORSessionGlass(
                borderRadius: BorderRadius.circular(24),
                child: TextButton(
                  onPressed: () => _setState(() => _hintDismissed = true),
                  child: Text(
                    [
                      ?devices.primaryKeyboardName,
                      ?devices.primaryMouseName,
                      '×',
                    ].join(' · '),
                    style: const TextStyle(color: Colors.white),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ),
        if (_useSidePanel) ...[
          Positioned.fill(
            right: sideRight,
            child: IgnorePointer(
              ignoring: !_sidePanel,
              child: GestureDetector(
                onTap: _closeSidePanel,
                child: AnimatedOpacity(
                  duration: ORMotion.normal,
                  opacity: _sidePanel ? 1 : 0,
                  child: const ColoredBox(color: Color(0x1A000000)),
                ),
              ),
            ),
          ),
          Positioned(
            top: dockTop + panelGap,
            bottom: panelGap,
            right: sideRight + panelGap,
            child: ClipRect(
              child: IgnorePointer(
                ignoring: !_sidePanel,
                child: ORBlurOpacityScope(
                  opacity: _sidePanel ? 1.0 : 0.0,
                  child: AnimatedSlide(
                    duration: ORMotion.normal,
                    curve: ORMotion.standard,
                    offset: _sidePanel ? Offset.zero : const Offset(1.05, 0),
                    child: _OperationsSheet(
                      side: true,
                      session: this,
                      onRotate: () => _m.landscape = !_m.landscape,
                      onExit: () => Navigator.pop(context),
                      onScreenshot: () {
                        _closeSidePanel();
                        unawaited(_takeScreenshot());
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
        if (landscape && !_inPip)
          Positioned(
            top: dockTop,
            bottom: 0,
            right: dockRight,
            child: ClipRect(
              child: sliding(
                LayoutBuilder(
                  builder: (context, box) {
                    final rail = SizedBox(height: dockHeight, child: sessionDock);
                    return box.maxHeight < dockHeight
                        ? SingleChildScrollView(primary: false, child: rail)
                        : Center(widthFactor: 1, child: rail);
                  },
                ),
                const Offset(1.1, 0),
              ),
            ),
          ),
      ],
    );
  }

  Widget _stage(
    BuildContext context, {
    EdgeInsets viewportInset = EdgeInsets.zero,
    EdgeInsets overlayInset = EdgeInsets.zero,
    EdgeInsets statsInset = EdgeInsets.zero,
    EdgeInsets keysInset = EdgeInsets.zero,
    EdgeInsets handleInset = EdgeInsets.zero,
    required bool toolbarVisible,
    required bool showShortcutKeys,
    required double coveredHeight,
  }) {
    _stageContext = context;
    final s = S.of(context);
    final t = context.or.text;
    final notice = widget.connection.notice;
    final pending = _live && !_sessionReady && !_recoveringPicture && !_inPip;
    final leftOverlay = overlayInset.left;
    final rightOverlay = overlayInset.right;
    final topOverlay = overlayInset.top;
    final canvas = LayoutBuilder(
      builder: (context, box) {
        final stage = box.biggest;
        final left = viewportInset.left.clamp(0.0, stage.width);
        final right = (stage.width - viewportInset.right).clamp(
          left,
          stage.width,
        );
        final top = viewportInset.top.clamp(0.0, stage.height);
        final bottom = (stage.height - viewportInset.bottom).clamp(
          top,
          stage.height,
        );
        // The picture stays inside the obstruction-free viewport; the floating
        // dock never moves it. Virtual keys stay clear of cutouts and dock.
        final viewport = Rect.fromLTRB(left, top, right, bottom);
        final handleLeft = handleInset.left.clamp(0.0, stage.width);
        final handleRight = (stage.width - handleInset.right).clamp(
          handleLeft,
          stage.width,
        );
        final handleTop = handleInset.top.clamp(0.0, stage.height);
        _vkFullArea = Rect.fromLTRB(
          handleLeft,
          handleTop,
          handleRight,
          stage.height,
        );
        final keysLeft = keysInset.left.clamp(0.0, stage.width);
        final keysRight = (stage.width - keysInset.right).clamp(
          keysLeft,
          stage.width,
        );
        final keysTop = keysInset.top.clamp(0.0, stage.height);
        final keysBottom = (stage.height - keysInset.bottom).clamp(
          keysTop,
          stage.height,
        );
        final keysArea = Rect.fromLTRB(keysLeft, keysTop, keysRight, keysBottom);
        final base = _baseScreenRect(viewport, coveredHeight);
        final stageRect = Offset.zero & stage;
        _lastBaseRect = base;
        _lastStageViewport = viewport;
        _lastStageRect = stageRect;
        _pan = _clampPan(_pan, viewport, base, _zoom, stageRect);
        if (viewport != _lastViewport) {
          _lastViewport = viewport;
          if (_controlAllowed) {
            _pan = _panToRevealCursor(viewport, base, stageRect);
          }
        }
        final screen = _pictureAt(base, _zoom, _pan, stageRect);
        final visibleRect = screen.intersect(stageRect);
        _pictureRect = visibleRect.width > 0 && visibleRect.height > 0
            ? visibleRect
            : Rect.zero;
        _syncAndroidOverlayPause();
        _syncAndroidNativeBlur(context);
        _syncAndroidUnderlayHole(deferred: true);
        void moveCursor(Offset delta) =>
            _moveCursorByPixels(delta, viewport, base, stageRect);
        final controls = _controlAllowed && !_inPip;
        final nativeTouchStage = _nativeTouchActive;
        final showLocalCursor = _usesLocalCursor && _controlAllowed;

        return ClipRect(
          key: _stageKey,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Trackpad / touch / pinch-zoom surface (the whole stage).
              Positioned.fill(
                child: _trackStageGestures(
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    supportedDevices: const {
                      PointerDeviceKind.touch,
                      PointerDeviceKind.stylus,
                    },
                    onScaleStart: nativeTouchStage
                        ? null
                        : (d) {
                            // Flutter also feeds pan/zoom into ScaleGestureRecognizer,
                            // even with supportedDevices restricted to touch/stylus.
                            _trackpadScale =
                                d.kind == PointerDeviceKind.trackpad;
                            if (_trackpadScale) return;
                            _scaleStartZoom = _zoom;
                            _scaleStartPan = _pan;
                            _scaleStartFocal = d.localFocalPoint;
                            _lastFocal = d.localFocalPoint;
                            _twoFingerGesture = null;
                            _touchDragging = false;
                            if (controls &&
                                _m.touchMode &&
                                !_isZoomed &&
                                !_stageHadMultiplePointers &&
                                d.pointerCount == 1) {
                              _twoFingerTap.reset();
                              final p = _stageToRemote(
                                _stageTouchOrigin,
                                screen,
                              );
                              _m.cursor = p;
                              _sendMove(p);
                              _sendButton(0, down: true);
                              _touchDragging = true;
                            }
                          },
                    onScaleUpdate: nativeTouchStage
                        ? null
                        : (d) {
                            if (_trackpadScale) return;
                            if (d.pointerCount >= 2) {
                              if (_touchDragging) {
                                _sendButton(0, down: false);
                                _touchDragging = false;
                              }
                              final travel =
                                  d.localFocalPoint - _scaleStartFocal;
                              // Classify once so a scroll cannot turn into a zoom mid-swipe.
                              if (_twoFingerGesture == null) {
                                if (!controls || (d.scale - 1).abs() > 0.08) {
                                  _twoFingerGesture = _TwoFingerGesture.zoom;
                                } else if (travel.distance >= 8) {
                                  _twoFingerGesture = _TwoFingerGesture.scroll;
                                }
                              }
                              if (_twoFingerGesture != null) {
                                _twoFingerTap.reset();
                              }
                              if (_twoFingerGesture == _TwoFingerGesture.zoom) {
                                final nextZoom = (_scaleStartZoom * d.scale)
                                    .clamp(1.0, 4.0);
                                final nextPan = _clampPan(
                                  _scaleStartPan + travel,
                                  viewport,
                                  base,
                                  nextZoom,
                                  stageRect,
                                );
                                _setState(() {
                                  if (nextZoom != _zoom) {
                                    _zoomIndicatorTimer?.cancel();
                                    _showZoomIndicator = true;
                                  }
                                  _zoom = nextZoom;
                                  _pan = nextZoom <= 1.01
                                      ? Offset.zero
                                      : nextPan;
                                });
                              } else if (_twoFingerGesture ==
                                  _TwoFingerGesture.scroll) {
                                final delta = d.localFocalPoint - _lastFocal;
                                const scrollGain = 7.0;
                                _sendWheel(
                                  (-delta.dx * scrollGain).round(),
                                  (-delta.dy * scrollGain).round(),
                                );
                                _lastFocal = d.localFocalPoint;
                              }
                              return;
                            }

                            // Single finger.
                            if (_stageHadMultiplePointers) return;
                            if (!controls) {
                              // In view-only mode, single finger pans when zoomed in.
                              if (_isZoomed) {
                                _setState(
                                  () => _pan = _clampPan(
                                    _pan + d.focalPointDelta,
                                    viewport,
                                    base,
                                    _zoom,
                                    stageRect,
                                  ),
                                );
                              }
                              return;
                            }
                            if (_m.touchMode) {
                              if (_touchDragging) {
                                final p = _stageToRemote(
                                  d.localFocalPoint,
                                  screen,
                                );
                                _m.cursor = p;
                                _sendMove(p);
                              } else if (_isZoomed) {
                                _setState(
                                  () => _pan = _clampPan(
                                    _pan + d.focalPointDelta,
                                    viewport,
                                    base,
                                    _zoom,
                                    stageRect,
                                  ),
                                );
                              }
                            } else {
                              moveCursor(d.focalPointDelta);
                            }
                          },
                    onScaleEnd: nativeTouchStage
                        ? null
                        : (_) {
                            if (_trackpadScale) return;
                            if (_twoFingerGesture == _TwoFingerGesture.zoom &&
                                _showZoomIndicator) {
                              _zoomIndicatorTimer?.cancel();
                              _zoomIndicatorTimer = Timer(
                                const Duration(milliseconds: 600),
                                () {
                                  if (mounted) {
                                    _setState(() => _showZoomIndicator = false);
                                  }
                                },
                              );
                            }
                            if (_touchDragging) {
                              _sendButton(0, down: false);
                              _touchDragging = false;
                            }
                          },
                    onTapUp: !controls || nativeTouchStage
                        ? null
                        : (d) {
                            if (_stageHadMultiplePointers) return;
                            if (_m.touchMode) {
                              final p = _stageToRemote(d.localPosition, screen);
                              _m.cursor = p;
                              _sendTapClick(0, at: p);
                            } else {
                              _sendTapClick(0);
                            }
                          },
                    child: _punchAndroidVideoHole
                        ? CustomPaint(
                            painter: _StageHoleMaskPainter(_pictureRect!),
                            child: const SizedBox.expand(),
                          )
                        : const ColoredBox(color: Colors.black),
                  ),
                  holdDrag:
                      controls && !nativeTouchStage && (!_m.touchMode || _isZoomed),
                  screen: screen,
                  moveCursor: moveCursor,
                ),
              ),
              Positioned.fromRect(
                rect: viewport,
                child: SizedBox(
                  key: const ValueKey('phone-session-viewport'),
                  child: _Entrance(
                    key: ValueKey('picture-${!_live || _hasShownPicture}'),
                    completed: _skipEntrance,
                    duration: const Duration(milliseconds: 520),
                    scale: _live ? 1.06 : 1.03,
                    child: StatsPicture(
                      key: _statsPicture,
                      child: _remotePicture(
                        screen.shift(-viewport.topLeft),
                        screenInStage: screen,
                        stageRect: stageRect,
                        showLocalCursor: showLocalCursor,
                      ),
                    ),
                  ),
                ),
              ),
              if (_live)
                Positioned.fill(
                  left: leftOverlay,
                  top: topOverlay,
                  right: rightOverlay,
                  child: _phase == RemotePhase.switching && !_connectionCovered &&
                          (_switchingToControl || !_firstConnection)
                      ? (_switchingToControl
                            ? ReconnectOverlay(
                                key: const ValueKey(
                                  'switching-to-control-overlay',
                                ),
                                label: _switchingWaitingApproval && _remote?.expectsAssistPrompt == true
                                    ? s.waitingControlApproval(
                                        widget.deviceName,
                                      )
                                    : s.switchingToControl,
                                delay: Duration.zero,
                              )
                            : const ReconnectOverlay())
                      : AnimatedSwitcher(
                        duration: const Duration(milliseconds: 360),
                        layoutBuilder: (current, previous) => Stack(
                          fit: StackFit.expand,
                          children: [...previous, ?current],
                        ),
                        child: !_sessionReady
                            ? _StatusOverlay(
                                key: ValueKey(
                                  _connectionCovered && notice?.opening != true
                                      ? 'update'
                                      : _phase == RemotePhase.failed || _phase == RemotePhase.ended
                                      ? _phase
                                      : 'connecting',
                                ),
                                deviceName: widget.deviceName,
                                phase: _phase == RemotePhase.waiting && _remote?.expectsAssistPrompt != true
                                    ? RemotePhase.connecting
                                    : _phase,
                                error: _error,
                                notice: _connectionCovered && notice?.opening != true ? notice : null,
                                reconnecting: _connectedOnce || widget.connection.generation > 0,
                                connected: _connectedOnce,
                                onCopyDiagnostics: SessionDiagnostics.enabled
                                    ? _copyDiagnostics
                                    : null,
                                retryLabel: _assistProblem != null
                                    ? s.connectWithCode
                                    : _offerAutomaticRoute
                                    ? s.useAutomaticRoute
                                    : s.remoteDisplayReconnect,
                                onRetry: _assistProblem != null
                                    ? () => _retryAssistCode(_assistProblem!)
                                    : _offerAutomaticRoute
                                    ? () => _setRelay(false)
                                    : reconnect,
                                onExit: () => Navigator.pop(context),
                              )
                            : const SizedBox.shrink(),
                      ),
                ),
              if (!pending && notice != null && !notice.coversPicture && !_inPip)
                Positioned(
                  top: topOverlay + ORSpace.md,
                  left: leftOverlay + ORSpace.md,
                  right: rightOverlay + ORSpace.md,
                  child: Center(child: SessionNoticeBanner(notice: notice, overPicture: true)),
                ),
              if (_m.stats &&
                  !_inPip &&
                  !_vkEditing &&
                  !_vkMenuOpen &&
                  (_sessionReady || _recoveringPicture))
                Positioned(
                  left: statsInset.left,
                  top: statsInset.top,
                  child: SessionNetworkOverlay(
                    picture: _statsPicture,
                    stats: _live
                        ? _hudStats
                        : sessionNetworkPreviewStats.copyWith(since: _since),
                  ),
                ),
              Positioned(
                top: topOverlay + ORSpace.md,
                left: leftOverlay,
                right: rightOverlay,
                child: IgnorePointer(
                  child: Center(
                    child: AnimatedSwitcher(
                      duration: ORMotion.fast,
                      child: _showZoomIndicator
                          ? _Capsule(
                              key: const ValueKey(
                                'phone-session-zoom-indicator',
                              ),
                              child: Text(
                                '${_zoom.toStringAsFixed(1)}×',
                                style: t.bodyStrong,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
              if (_remoteWindows.activeMobileStream case final activeWin?)
                if (!_inPip)
                  Positioned(
                    top: topOverlay + ORSpace.sm,
                    left: leftOverlay + ORSpace.md,
                    right: rightOverlay + ORSpace.md,
                    child: Center(
                      child: _Capsule(
                        key: const ValueKey('phone-window-bar'),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            () {
                              final item = _remoteWindows.windows
                                  .where((w) => w.windowId == activeWin.windowId)
                                  .firstOrNull;
                              final key = item?.iconKey ?? 'pid_${activeWin.pid}';
                              final iconBytes = _remoteWindows.icons[key];
                              if (iconBytes != null && iconBytes.isNotEmpty) {
                                return ClipRRect(
                                  borderRadius: BorderRadius.circular(3),
                                  child: Image.memory(
                                    iconBytes,
                                    width: 14,
                                    height: 14,
                                    fit: BoxFit.contain,
                                    gaplessPlayback: true,
                                  ),
                                );
                              }
                              return const Icon(
                                AppIcons.window,
                                size: 14,
                                color: Colors.white70,
                              );
                            }(),
                            const SizedBox(width: 6),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 160),
                              child: Text(
                                activeWin.appName.isNotEmpty ? activeWin.appName : activeWin.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.caption.copyWith(color: Colors.white),
                              ),
                            ),
                            if (_remoteWindows.stats[activeWin.slot]?.frameLatencyMs case final lat?) ...[
                              const SizedBox(width: 6),
                              Text(
                                '${lat.round()} ms',
                                style: t.mono.copyWith(color: Colors.white70, fontSize: 11),
                              ),
                            ],
                            const SizedBox(width: 8),
                            GestureDetector(
                              onTap: () => _remoteWindows.returnToFullscreen(),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  child: Text(
                                    s.returnToFullscreen,
                                    style: t.caption.copyWith(color: Colors.white),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              if (_remoteWindows.activeMobileStream case final activeWin?)
                if (!_inPip && (activeWin.isSecureDesktop || activeWin.minimized))
                  Positioned.fill(
                    child: ColoredBox(
                      color: const Color(0xCC121318),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(ORSpace.lg),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                activeWin.isSecureDesktop
                                    ? s.windowSecureDesktopNotice
                                    : s.windowMinimizedTapHint,
                                textAlign: TextAlign.center,
                                style: t.body.copyWith(color: Colors.white),
                              ),
                              const SizedBox(height: ORSpace.md),
                              ORButton(
                                label: activeWin.isSecureDesktop
                                    ? s.returnToFullscreenAction
                                    : s.windowOpenAction,
                                onPressed: () {
                                  if (activeWin.isSecureDesktop) {
                                    _remoteWindows.returnToFullscreen();
                                  } else {
                                    _remoteWindows.focusWindow(activeWin.slot, activeWin.epoch);
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              if (_m.viewOnly && !_switchingToControl)
                Positioned(
                  top: topOverlay + 44,
                  left: leftOverlay,
                  right: rightOverlay,
                  child: Center(
                    child: _Capsule(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            AppIcons.visibility,
                            size: 14,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            s.viewOnlyHint,
                            style: t.caption.copyWith(color: Colors.white),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              // Virtual keys from the current layout, or the layout editor.
              if (_vkEditing)
                ..._vkEditorLayer(context, keysArea, barInset: overlayInset)
              else if (_sessionReady || _recoveringPicture) ...[
                ..._vkControls(
                  context,
                  keysArea,
                  controls: controls,
                  toolbarVisible: toolbarVisible,
                  moveCursor: moveCursor,
                ),
                if (controls && _vkEditor == null)
                  ..._vkPill(context, keysArea),
                if (_vkEditor != null)
                  ..._vkEditorLayer(context, keysArea, barInset: overlayInset),
              ],
              // Keep the editor mounted when the shortcut row appears above it.
              Positioned(
                key: const ValueKey('phone-session-keyboard-input'),
                left: 0,
                bottom: 0,
                width: 1,
                height: 1,
                child: Opacity(
                  opacity: 0,
                  child: TextField(
                    focusNode: _keyboardFocus,
                    controller: _keyboardField,
                    autocorrect: false,
                    // Flutter marks Android fields without suggestions as
                    // visible-password fields, which can switch the system IME.
                    enableSuggestions:
                        defaultTargetPlatform == TargetPlatform.android,
                    enableIMEPersonalizedLearning: false,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) {
                      if (_live && _canControl) _sendKeyTap('Enter');
                      _resetKeyboardSentinel();
                      if (_controlAllowed) _keyboardFocus.requestFocus();
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
    return Column(
      children: [
        Expanded(child: canvas),
        if (showShortcutKeys)
          Padding(
            padding: EdgeInsets.only(left: leftOverlay, right: rightOverlay),
            child: _ShortcutKeys(
              remoteIsMac: _remoteIsMac,
              activeModifiers: _stickyModifiers,
              onKey: (label, code, isModifier) {
                if (!_live) {
                  _showHint(label);
                } else if (isModifier) {
                  _toggleStickyModifier(code);
                } else {
                  _sendKeyTap(code);
                }
              },
            ),
          ),
      ],
    );
  }

  bool get _androidUnderlayActive {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    final picture = _held?.viewer ?? _viewer;
    final hdr = _held?.hdr ?? _showHDR;
    final color = _held == null ? _colorTextureId : _held!.colorTexture;
    final target = _held == null ? _mobileVideo : _heldVideo;
    if (!_live ||
        _connectionCovered ||
        picture == null ||
        _videoSize == null && _held == null ||
        _remoteWindows.activeMobileTextureId != null ||
        (_held == null ? _multiScreen.merged : _held!.screens) != null) {
      return false;
    }
    final path = MainVideoPath.select(
      platform: defaultTargetPlatform,
      nativeVideo: target?.id == picture.id,
      hdr: hdr,
      separateColorTexture: color != null,
    );
    return path == MainVideoPath.mobileNative && _mobileVideoShown;
  }

  bool get _androidOverlayFreezesVideo =>
      _sidePanel || _bottomSheetOpen || _modalOpen || _vkLibraryOpen;

  bool get _punchAndroidVideoHole =>
      _androidUnderlayActive &&
      _pictureRect != null &&
      !_pictureRect!.isEmpty;

  void _syncAndroidNativeBlur(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final controller = ORNativeBlurScope.maybeControllerOf(context);
    _androidNativeBlur = controller;
    if (controller == null) return;
    if (_androidNativeBlurSupported == null) {
      _androidNativeBlurSupported = false;
      unawaited(
        OpenRemoteNative.supportsNativeBlur().then((supported) {
          if (!mounted) return;
          _androidNativeBlurSupported = supported;
          if (supported && _androidUnderlayActive) {
            _androidNativeBlur?.active = true;
          }
        }),
      );
    }
    final want = _androidUnderlayActive && _androidNativeBlurSupported == true;
    if (controller.active != want) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final next =
            _androidUnderlayActive && _androidNativeBlurSupported == true;
        if (_androidNativeBlur?.active != next) {
          _androidNativeBlur?.active = next;
        }
      });
    }
  }

  void _syncAndroidOverlayPause() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final wantPause = _androidUnderlayActive && _androidOverlayFreezesVideo;
    if (wantPause == _overlayPauseRequested) return;
    _overlayPauseRequested = wantPause;
    final viewer = _held?.viewer ?? _viewer;
    if (viewer != null) {
      unawaited(viewer.setNativeVideoOverlayPaused(wantPause));
    }
  }

  void _syncAndroidUnderlayHole({bool deferred = false}) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final want = _punchAndroidVideoHole;
    if (MobileVideo.underlayHole.value == want) return;
    if (!deferred) {
      MobileVideo.underlayHole.value = want;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final next = _punchAndroidVideoHole;
      if (MobileVideo.underlayHole.value != next) {
        MobileVideo.underlayHole.value = next;
      }
    });
  }

  Widget _mainVideo(
    ORRemoteViewer picture,
    bool hdr, {
    required Rect screen,
    required Rect screenInStage,
    required Rect visibleInStage,
    required Rect visibleInViewport,
    required Rect stageRect,
  }) {
    final color = _held == null ? _colorTextureId : _held!.colorTexture;
    final target = _held == null ? _mobileVideo : _heldVideo;
    final path = MainVideoPath.select(
      platform: defaultTargetPlatform,
      nativeVideo: target?.id == picture.id,
      hdr: hdr,
      // Android 4:4:4 is verified on its own SurfaceTexture, not on SurfaceView.
      separateColorTexture: color != null,
    );
    if (path == MainVideoPath.mobileHdr) {
      return Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fromRect(
            rect: screen,
            child: StatsNativeVideo(
              id: picture.id,
              child: _videoSurface(
                'openremote_native/hdr',
                picture.id,
                picture.id,
              ),
            ),
          ),
        ],
      );
    }
    final texture = Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fromRect(
          rect: screen,
          child: Texture(
            textureId: color ?? picture.textureId,
            filterQuality: FilterQuality.medium,
          ),
        ),
      ],
    );
    if (path != MainVideoPath.mobileNative || target == null) return texture;
    return MobileVideo(
      target: target,
      texture: texture,
      onShownChanged: (shown) {
        if (!mounted || _mobileVideoShown == shown) return;
        _setState(() {
          _mobileVideoShown = shown;
          if (!shown) _overlayPauseRequested = false;
        });
        _syncAndroidOverlayPause();
        _syncAndroidUnderlayHole();
      },
      surface: (generation) => defaultTargetPlatform == TargetPlatform.android
          ? _AndroidUnderlayVideo(
              key: ValueKey(('android-underlay', picture.id, generation)),
              viewer: picture,
              generation: generation,
              stageKey: _stageKey,
              screen: screenInStage,
              clip: stageRect,
            )
          : Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fromRect(
                  rect: visibleInViewport.isEmpty ? screen : visibleInViewport,
                  child: _IOSNativeVideo(
                    key: ValueKey(('ios-native-video', picture.id, generation)),
                    viewer: picture,
                    screenInStage: screenInStage,
                    visibleInStage: visibleInStage,
                    child: _videoSurface(
                      'openremote_native/mobile-video',
                      picture.id,
                      {'id': picture.id, 'generation': generation},
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _videoSurface(String type, String id, Object arguments) {
    final key = ValueKey((type, id));
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return UiKitView(
        key: key,
        viewType: type,
        creationParams: arguments,
        creationParamsCodec: const StandardMessageCodec(),
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      );
    }
    return PlatformViewLink(
      key: key,
      viewType: type,
      surfaceFactory: (context, controller) => AndroidViewSurface(
        controller: controller as AndroidViewController,
        gestureRecognizers: const {},
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      ),
      onCreatePlatformView: (params) =>
          PlatformViewsService.initExpensiveAndroidView(
              id: params.id,
              viewType: params.viewType,
              layoutDirection: Directionality.of(context),
              creationParams: arguments,
              creationParamsCodec: const StandardMessageCodec(),
            )
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..create(),
    );
  }

  Widget _remotePicture(
    Rect screen, {
    required Rect screenInStage,
    required Rect stageRect,
    required bool showLocalCursor,
  }) {
    final picture = _held?.viewer ?? _viewer;
    final hdr = _held?.hdr ?? _showHDR;
    final mobileWindowTex = _remoteWindows.activeMobileTextureId;
    final rawVisible = screenInStage.intersect(stageRect);
    final visibleInStage = rawVisible.width > 0 && rawVisible.height > 0
        ? rawVisible
        : Rect.zero;
    final visibleInViewport = visibleInStage.isEmpty
        ? Rect.zero
        : visibleInStage.shift(screen.topLeft - screenInStage.topLeft);
    final livePicture =
        _live &&
        !_connectionCovered &&
        (mobileWindowTex != null ||
            (picture != null && (_held != null || _videoSize != null)));
    final useMainVideo =
        livePicture &&
        mobileWindowTex == null &&
        (_held == null ? _multiScreen.merged : _held!.screens) == null &&
        picture != null;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        // Remote video texture (or wallpaper placeholder while connecting / in demo).
        if (useMainVideo)
          Positioned.fill(
            child: IgnorePointer(
              child: _mainVideo(
                picture,
                hdr,
                screen: screen,
                screenInStage: screenInStage,
                visibleInStage: visibleInStage,
                visibleInViewport: visibleInViewport,
                stageRect: stageRect,
              ),
            ),
          )
        else
          Positioned.fromRect(
            rect: screen,
            child: IgnorePointer(
              child: livePicture
                  ? (mobileWindowTex != null
                        ? Texture(
                            textureId: mobileWindowTex,
                            filterQuality: FilterQuality.medium,
                          )
                        : MultiScreenPicture(
                            layout:
                                (_held == null
                                    ? _multiScreen.merged
                                    : _held!.screens)!,
                            mainTexture: picture!.textureId,
                          ))
                  : _RemoteDesktop(
                      seed: widget.seed,
                      wallpaper: widget.wallpaper,
                      privacy: _m.privacyScreen,
                      showFakeWindow: !_live,
                    ),
            ),
          ),
        if (livePicture && _m.privacyScreen)
          Positioned.fromRect(
            rect: screen,
            child: IgnorePointer(
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.12),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(
                      AppIcons.shield,
                      color: Colors.white.withValues(alpha: 0.55),
                      size: 18,
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (showLocalCursor)
          Positioned.fromRect(
            rect: screen,
            child: IgnorePointer(
              child: ClipRect(
                child: ValueListenableBuilder(
                  valueListenable: _m._cursorPosition,
                  builder: (context, position, _) {
                    // Keep the cursor drawable inside the clipped preview.
                    final point = Offset(
                      math.min(
                        position.dx * screen.width,
                        math.max(0.0, screen.width - 1),
                      ),
                      math.min(
                        position.dy * screen.height,
                        math.max(0.0, screen.height - 1),
                      ),
                    );
                    return Stack(
                      children: [
                        _m._cursorShape?.drawAt(screen.size, point) ??
                            Positioned(
                              left: point.dx,
                              top: point.dy,
                              child: const ORRemoteCursor(
                                key: ValueKey('local-cursor-overlay'),
                                size: 20,
                              ),
                            ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Paints opaque black everywhere outside [hole], punching a transparent window
/// in Flutter's translucent SurfaceView so the native Android underlay
/// SurfaceView composites directly behind it without Hybrid Composition.
class _StageHoleMaskPainter extends CustomPainter {
  const _StageHoleMaskPainter(this.hole);

  final Rect hole;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(hole);
    canvas.drawPath(path, Paint()..color = Colors.black);
  }

  @override
  bool shouldRepaint(_StageHoleMaskPainter oldDelegate) =>
      oldDelegate.hole != hole;
}

/// Binds the Activity-level Android underlay SurfaceView to this widget's
/// global physical pixel bounds without using Flutter PlatformView Hybrid
/// Composition (`initExpensiveAndroidView`).
class _AndroidUnderlayVideo extends StatefulWidget {
  const _AndroidUnderlayVideo({
    super.key,
    required this.viewer,
    required this.generation,
    required this.stageKey,
    required this.screen,
    required this.clip,
  });

  final ORRemoteViewer viewer;
  final int generation;
  final GlobalKey stageKey;
  final Rect screen;
  final Rect clip;

  @override
  State<_AndroidUnderlayVideo> createState() => _AndroidUnderlayVideoState();
}

class _AndroidUnderlayVideoState extends State<_AndroidUnderlayVideo> {
  (int, int, int, int, int, int, int, int, int)? _lastSent;
  bool _syncScheduled = false;

  @override
  void initState() {
    super.initState();
    _scheduleSync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleSync();
  }

  @override
  void didUpdateWidget(covariant _AndroidUnderlayVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewer.id != widget.viewer.id) {
      unawaited(oldWidget.viewer.detachNativeVideoUnderlay());
      _lastSent = null;
    }
    if (oldWidget.generation != widget.generation ||
        oldWidget.screen != widget.screen ||
        oldWidget.clip != widget.clip) {
      _scheduleSync();
    }
  }

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (!mounted) return;
      _syncNow();
    });
  }

  void _syncNow() {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final stageBox =
        widget.stageKey.currentContext?.findRenderObject() as RenderBox?;
    late final Offset tl;
    late final Offset br;
    int clipLeft;
    int clipTop;
    int clipWidth;
    int clipHeight;
    if (stageBox != null && stageBox.hasSize && stageBox.attached) {
      // Compute from stageBox (outside _Entrance's opening scale transition)
      // so the underlay never latches a transient 1.06x entrance rect.
      tl = stageBox.localToGlobal(widget.screen.topLeft);
      br = stageBox.localToGlobal(widget.screen.bottomRight);
      final clipTl = stageBox.localToGlobal(widget.clip.topLeft);
      final clipBr = stageBox.localToGlobal(widget.clip.bottomRight);
      clipLeft = (clipTl.dx * dpr).round();
      clipTop = (clipTl.dy * dpr).round();
      clipWidth = ((clipBr.dx - clipTl.dx) * dpr).round();
      clipHeight = ((clipBr.dy - clipTl.dy) * dpr).round();
    } else {
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || !box.attached) return;
      tl = box.localToGlobal(Offset.zero);
      br = box.localToGlobal(box.size.bottomRight(Offset.zero));
      clipLeft = (tl.dx * dpr).round();
      clipTop = (tl.dy * dpr).round();
      clipWidth = ((br.dx - tl.dx) * dpr).round();
      clipHeight = ((br.dy - tl.dy) * dpr).round();
    }
    final left = (tl.dx * dpr).round();
    final top = (tl.dy * dpr).round();
    final width = ((br.dx - tl.dx) * dpr).round();
    final height = ((br.dy - tl.dy) * dpr).round();
    if (width <= 0 || height <= 0 || clipWidth <= 0 || clipHeight <= 0) return;

    final key = (
      widget.generation,
      left,
      top,
      width,
      height,
      clipLeft,
      clipTop,
      clipWidth,
      clipHeight,
    );
    if (key == _lastSent) return;
    _lastSent = key;
    unawaited(
      widget.viewer.setNativeVideoUnderlay(
        generation: widget.generation,
        left: left,
        top: top,
        width: width,
        height: height,
        clipLeft: clipLeft,
        clipTop: clipTop,
        clipWidth: clipWidth,
        clipHeight: clipHeight,
      ),
    );
  }

  @override
  void dispose() {
    unawaited(widget.viewer.detachNativeVideoUnderlay());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _scheduleSync();
    return const SizedBox.expand();
  }
}

/// Syncs the normalized UV crop rectangle to the iOS Metal video view whenever
/// pinch-zoom or panning clips the remote picture against the stage bounds,
/// keeping the `UiKitView` / `CAMetalLayer` capped to physical screen pixels.
class _IOSNativeVideo extends StatefulWidget {
  const _IOSNativeVideo({
    super.key,
    required this.viewer,
    required this.screenInStage,
    required this.visibleInStage,
    required this.child,
  });

  final ORRemoteViewer viewer;
  final Rect screenInStage;
  final Rect visibleInStage;
  final Widget child;

  @override
  State<_IOSNativeVideo> createState() => _IOSNativeVideoState();
}

class _IOSNativeVideoState extends State<_IOSNativeVideo> {
  (int, int, int, int) _lastSent = (0, 0, 100000, 100000);

  @override
  void initState() {
    super.initState();
    _syncCrop();
  }

  @override
  void didUpdateWidget(covariant _IOSNativeVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewer.id != widget.viewer.id) {
      _lastSent = (0, 0, 100000, 100000);
    }
    if (oldWidget.screenInStage != widget.screenInStage ||
        oldWidget.visibleInStage != widget.visibleInStage) {
      _syncCrop();
    }
  }

  void _syncCrop() {
    final full = widget.screenInStage;
    final vis = widget.visibleInStage;
    if (full.width <= 0 || full.height <= 0 || vis.width <= 0 || vis.height <= 0) {
      return;
    }
    final u0 = ((vis.left - full.left) / full.width).clamp(0.0, 1.0).toDouble();
    final v0 = ((vis.top - full.top) / full.height).clamp(0.0, 1.0).toDouble();
    final uw = (vis.width / full.width)
        .clamp(1e-4, math.max(1e-4, 1.0 - u0))
        .toDouble();
    final vh = (vis.height / full.height)
        .clamp(1e-4, math.max(1e-4, 1.0 - v0))
        .toDouble();
    final key = (
      (u0 * 100000).round(),
      (v0 * 100000).round(),
      (uw * 100000).round(),
      (vh * 100000).round(),
    );
    if (key == _lastSent) return;
    _lastSent = key;
    widget.viewer.setNativeVideoCrop(u0: u0, v0: v0, uw: uw, vh: vh);
  }

  @override
  void dispose() {
    if (_lastSent != (0, 0, 100000, 100000)) {
      widget.viewer.setNativeVideoCrop(u0: 0, v0: 0, uw: 1, vh: 1);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
