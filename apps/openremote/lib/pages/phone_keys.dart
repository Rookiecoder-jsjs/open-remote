// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Virtual keys at run time: the controls over the remote picture, the layout
/// pill with its quick menu, and the layout library.
extension _VirtualKeys on _PhoneSessionPageState {
  List<VKLayout> _vkBuiltIns(S s) => vkBuiltInLayouts((
    standard: s.vkStandard,
    wasd: s.vkWasd,
    arrows: s.vkArrows,
    empty: s.vkEmpty,
  ));

  VKLayout? _vkFind(S s, String id) =>
      _vkLibrary.byId(id) ??
      _vkBuiltIns(s).where((layout) => layout.id == id).firstOrNull;

  /// The layout on screen: the draft while editing, else the device's choice.
  /// The current layout (the draft while editing), placed for the current
  /// orientation.
  VKLayout _vkLayout(S s) =>
      (_vkEditor?.layout ?? _vkFind(s, _vkLayoutId) ?? _vkBuiltIns(s).first)
          .resolved(portrait: !_landscapeNow);

  bool get _vkEditing => _vkEditor != null && !_vkEditor!.trying;

  void _vkUse(String id) {
    _releaseAllInput();
    _vkLatched.clear();
    _m.updateOptions(() {
      _vkLayoutId = id;
      _vkVisible = true;
      _vkMenuOpen = false;
    });
  }

  void _vkSetVisible(bool visible) {
    _releaseAllInput();
    _vkLatched.clear();
    _m.updateOptions(() => _vkVisible = visible);
  }

  void _vkSetOpacity(double opacity) {
    _setState(() => _vkOpacity = opacity);
    unawaited(
      SharedPreferences.getInstance()
          .then((store) => store.setDouble(VKLibrary.opacityKey, opacity))
          .catchError((_) => true),
    );
  }

  void _vkSaveLibrary() => unawaited(_vkLibrary.save());

  // Input --------------------------------------------------------------------

  void _vkInput(String input, bool down, Object source) {
    if (vkMouseButton(input) case final int button) {
      _sendButton(button, down: down, source: source);
    } else if (!_remoteIsMac || !vkWindowsOnlyKeys.contains(input)) {
      _holdKey(input, down, source);
    }
  }

  void _vkPress(VKControl control, List<String> inputs, Object source) {
    if (!_canControl) return;
    unawaited(HapticFeedback.selectionClick());
    switch (control.trigger) {
      case VKTrigger.hold:
        for (final input in inputs) {
          _vkInput(input, true, source);
        }
      case VKTrigger.tap:
        for (final input in inputs) {
          _vkInput(input, true, source);
        }
        for (final input in inputs.reversed) {
          _vkInput(input, false, source);
        }
      case VKTrigger.toggle:
        final latched = _vkLatched.contains(control.id);
        for (final input in latched ? inputs.reversed : inputs) {
          _vkInput(input, !latched, source);
        }
        _setState(() {
          if (!_vkLatched.remove(control.id)) _vkLatched.add(control.id);
        });
    }
  }

  void _vkRelease(VKControl control, List<String> inputs, Object source) {
    if (control.trigger != VKTrigger.hold) return;
    for (final input in inputs.reversed) {
      _vkInput(input, false, source);
    }
  }

  void _vkStick(VKControl control, Offset direction) {
    if (!_canControl) return;
    const deadZone = 0.35;
    final keys = control.dpad == VKDpad.wasd
        ? const ['KeyW', 'KeyA', 'KeyS', 'KeyD']
        : const ['ArrowUp', 'ArrowLeft', 'ArrowDown', 'ArrowRight'];
    final wanted = <String>{
      if (direction.dy < -deadZone) keys[0],
      if (direction.dx < -deadZone) keys[1],
      if (direction.dy > deadZone) keys[2],
      if (direction.dx > deadZone) keys[3],
    };
    final previous = _joystickKeys[control.id] ?? const <String>{};
    for (final code in previous.difference(wanted)) {
      _holdKey(code, false, control.id);
    }
    for (final code in wanted.difference(previous)) {
      _holdKey(code, true, control.id);
    }
    if (wanted.isEmpty) {
      _joystickKeys.remove(control.id);
    } else {
      _joystickKeys[control.id] = wanted;
    }
  }

  // Drawing ------------------------------------------------------------------

  String _vkCap(VKControl control, S s) {
    if (control.label case final String label) return label;
    String name(String input) => vkInputLabel(
      input,
      mac: _remoteIsMac,
      left: s.vkMouseShort(0),
      right: s.vkMouseShort(2),
      middle: s.vkMouseShort(1),
    );
    return switch (control.type) {
      VKType.key || VKType.mouse => name(control.inputs.single),
      VKType.combo => control.inputs.map(name).join('+'),
      _ => s.vkTypeName(control.type),
    };
  }

  /// The toolbar button sits over where the dock was, so it is placed in the
  /// whole stage; other controls keep clear of the dock.
  Rect _vkAreaFor(VKControl control, Rect area) =>
      control.type == VKType.handle && !_vkFullArea.isEmpty
      ? _vkFullArea
      : area;

  /// Top-left corner of [control] inside [area], kept on screen.
  Offset _vkOrigin(VKControl control, Rect area) {
    area = _vkAreaFor(control, area);
    final w = control.width, h = control.height;
    return Offset(
      (area.left + control.cx * area.width - w / 2).clamp(
        area.left,
        math.max(area.left, area.right - w),
      ),
      (area.top + control.cy * area.height - h / 2).clamp(
        area.top,
        math.max(area.top, area.bottom - h),
      ),
    );
  }

  /// A control's face. With [live] false it is drawn without reacting.
  Widget _vkFace(
    BuildContext context,
    VKControl control, {
    required bool live,
    ValueChanged<Offset>? moveCursor,
  }) {
    final s = S.of(context);
    final w = control.width, h = control.height;
    switch (control.type) {
      case VKType.key || VKType.combo || VKType.mouse:
        return ORPadButton(
          label: _vkCap(control, s),
          semanticLabel: control.type == VKType.mouse
              ? s.vkMouseName(vkMouseButton(control.inputs.single)!)
              : null,
          glyph: control.type == VKType.mouse && control.label == null
              ? switch (control.inputs.single) {
                  'MouseLeft' => ORPadMousePart.left,
                  'MouseRight' => ORPadMousePart.right,
                  _ => ORPadMousePart.wheel,
                }
              : null,
          width: w,
          height: h,
          enabled: live,
          active: _vkLatched.contains(control.id),
          onDown: () => _vkPress(control, control.inputs, control.id),
          onUp: () => _vkRelease(control, control.inputs, control.id),
        );
      case VKType.mousePair:
        return ORPadMousePair(
          width: w,
          height: h,
          leftLabel: s.vkMouseShort(0),
          rightLabel: s.vkMouseShort(2),
          enabled: live,
          onButton: (button, down) {
            if (down) unawaited(HapticFeedback.selectionClick());
            _sendButton(button, down: down, source: (control.id, button));
          },
        );
      case VKType.wheel:
        return ORPadWheel(
          width: w,
          height: h,
          semanticLabel: s.scrollWheel,
          enabled: live,
          onScroll: (dy) => _sendWheel(0, (dy * 6.4 * control.speed).round()),
        );
      case VKType.dpad:
        return ORPadStick(
          size: w,
          enabled: live,
          semanticLabel: s.vkTypeName(VKType.dpad),
          labels: control.dpad == VKDpad.wasd
              ? const ['W', 'A', 'S', 'D']
              : const ['↑', '←', '↓', '→'],
          onChanged: (direction) => _vkStick(control, direction),
        );
      case VKType.cursor:
        return Listener(
          onPointerDown: (_) => _resetRelativeMoveRemainder(),
          onPointerUp: (_) => _resetRelativeMoveRemainder(),
          onPointerCancel: (_) => _resetRelativeMoveRemainder(),
          child: ORPadCursor(
            size: w,
            enabled: live,
            semanticLabel: s.vkTypeName(VKType.cursor),
            onMove: moveCursor,
            onTap: () {
              if (!_canControl) return;
              unawaited(HapticFeedback.selectionClick());
              _sendTapClick(0);
            },
          ),
        );
      case VKType.handle:
        return ORPadHandle(
          size: w,
          semanticLabel: s.showToolbar,
          onTap: live ? () => _setToolbarShown(true) : null,
        );
    }
  }

  /// Whether [control] belongs on screen right now. The toolbar handle shows
  /// even in view-only mode, so the hidden toolbar can always come back.
  bool _vkShows(
    VKControl control, {
    required bool controls,
    required bool toolbarVisible,
  }) => switch (control.type) {
    VKType.handle => !toolbarVisible && !_inPip,
    VKType.cursor => controls && !_m.touchMode && _vkVisible,
    _ => controls && _vkVisible,
  };

  /// The run-time controls for the stage.
  List<Widget> _vkControls(
    BuildContext context,
    Rect area, {
    required bool controls,
    required bool toolbarVisible,
    required ValueChanged<Offset> moveCursor,
  }) {
    final layout = _vkLayout(S.of(context));
    var order = 0;
    return [
      for (final control in layout.controls)
        if (_vkShows(
          control,
          controls: controls,
          toolbarVisible: toolbarVisible,
        ))
          Positioned(
            key: ValueKey('vk-${layout.id}-${control.id}'),
            left: _vkOrigin(control, area).dx,
            top: _vkOrigin(control, area).dy,
            // Controls pop in one after another as the picture appears.
            child: _Entrance(
              delay: Duration(milliseconds: 180 + 45 * order++),
              duration: const Duration(milliseconds: 380),
              scale: 0.4,
              curve: Curves.easeOutBack,
              child: Opacity(
                opacity: control.type == VKType.handle ? 1 : _vkOpacity,
                child: _vkFace(
                  context,
                  control,
                  live: true,
                  moveCursor: moveCursor,
                ),
              ),
            ),
          ),
    ];
  }

  // Pill and quick menu -------------------------------------------------------

  /// The layout tab: a small handle on the left edge that stays out of the
  /// picture. A tap opens the quick menu to its right, a long press opens
  /// the editor, and dragging moves it up or down.
  List<Widget> _vkPill(BuildContext context, Rect area) {
    final s = S.of(context);
    final layout = _vkLayout(s);
    final media = MediaQuery.of(context);
    final pad = media.padding;
    final viewPad = media.viewPadding;
    const tabWidth = 26.0, tabHeight = 52.0;
    final minTop =
        math.max(area.top, math.max(viewPad.top, pad.top)) + ORSpace.sm;
    final maxTop = math.max(minTop, area.bottom - tabHeight - ORSpace.sm);
    final rawTop = (area.top + _vkTabY * area.height - tabHeight / 2)
        .clamp(minTop, maxTop)
        .toDouble();
    // Keep the flat-edged handle flush against the physical left edge (x = 0)
    // instead of floating out past a left cutout, and steer clear of the
    // centered cutout band (Dynamic Island / punch-hole) vertically.
    double top = rawTop;
    if (area.left > 0 && area.height >= 240) {
      final mid = area.top + area.height / 2;
      final deadHalf = math.min(area.height * 0.18, 72.0);
      final upperMaxTop = mid - deadHalf - tabHeight;
      final lowerMinTop = mid + deadHalf;
      if (upperMaxTop >= minTop && lowerMinTop <= maxTop) {
        final center = rawTop + tabHeight / 2;
        if (rawTop > upperMaxTop && rawTop < lowerMinTop) {
          top = center < mid ? upperMaxTop : lowerMinTop;
        }
      }
    }
    final accent = context.or.colors.accent;
    final tab = Semantics(
      button: true,
      label: '${s.vkTitle} · ${layout.name}',
      child: GestureDetector(
        key: const ValueKey('vk-pill'),
        behavior: HitTestBehavior.opaque,
        onTap: () {
          final opening = !_vkMenuOpen;
          if (opening) _releaseAllInput();
          _setState(() => _vkMenuOpen = opening);
          _syncMobileInputState();
        },
        onLongPress: () {
          unawaited(HapticFeedback.mediumImpact());
          _vkEdit(layout);
        },
        onVerticalDragUpdate: (details) => _setState(
          () => _vkTabY =
              ((top + tabHeight / 2 + details.delta.dy - area.top) /
                      area.height)
                  .clamp(0.0, 1.0),
        ),
        onVerticalDragEnd: (_) => _savePreferences(),
        // A wider touch target than the visible tab.
        child: Padding(
          padding: const EdgeInsets.only(right: 10),
          child: AnimatedContainer(
            duration: ORMotion.fast,
            width: tabWidth,
            height: tabHeight,
            decoration: BoxDecoration(
              color: _vkMenuOpen
                  ? accent.withValues(alpha: 0.9)
                  : const Color(0xB31E1F23),
              borderRadius: const BorderRadius.horizontal(
                right: Radius.circular(tabHeight / 2),
              ),
              border: const Border(
                top: BorderSide(color: Color(0x26FFFFFF)),
                right: BorderSide(color: Color(0x26FFFFFF)),
                bottom: BorderSide(color: Color(0x26FFFFFF)),
              ),
            ),
            padding: const EdgeInsets.only(right: 3),
            child: Icon(
              _vkVisible
                  ? AppIcons.esports
                  : AppIcons.visibilityOff,
              size: 16,
              color: Colors.white,
            ),
          ),
        ),
      ),
    );
    // The menu sits beside the tab, kept clear of curved corners and bottom bar.
    final menuTop = math.max(minTop, area.top + ORSpace.md);
    final menuBottom = math.max(pad.bottom, 0.0) + ORSpace.sm;
    final room = MediaQuery.sizeOf(context).height - menuTop - menuBottom;
    final along = room <= 0
        ? 0.0
        : ((top + tabHeight / 2 - menuTop) / room).clamp(0.0, 1.0);
    // Keyed so the tab and the menu keep their state (and animations) when
    // the tap-away layer comes and goes in front of them.
    return [
      if (_vkMenuOpen)
        Positioned.fill(
          key: const ValueKey('vk-menu-scrim'),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              _setState(() => _vkMenuOpen = false);
              _syncMobileInputState();
            },
          ),
        ),
      Positioned(
        key: const ValueKey('vk-tab-slot'),
        top: top,
        left: 0,
        child: _Entrance(
          delay: const Duration(milliseconds: 260),
          offset: const Offset(-tabWidth, 0),
          child: tab,
        ),
      ),
      Positioned(
        key: const ValueKey('vk-menu-slot'),
        top: menuTop,
        bottom: menuBottom,
        left: math.max(area.left, tabWidth) + ORSpace.sm,
        child: Align(
          alignment: Alignment(-1, along * 2 - 1),
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            reverseDuration: const Duration(milliseconds: 160),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: ScaleTransition(
                alignment: Alignment(-1, along * 2 - 1),
                scale: Tween(begin: 0.9, end: 1.0).animate(animation),
                child: child,
              ),
            ),
            child: _vkMenuOpen
                ? _VKQuickMenu(session: this, current: layout)
                : const SizedBox.shrink(),
          ),
        ),
      ),
    ];
  }

  // Library ------------------------------------------------------------------

  void _vkOpenLibrary() {
    _releaseAllInput();
    _setState(() {
      _vkMenuOpen = false;
      _vkLibraryOpen = true;
    });
    _syncMobileInputState();
  }

  void _vkCloseLibrary() {
    _setState(() => _vkLibraryOpen = false);
    _syncMobileInputState();
  }
}

class _VKQuickMenu extends StatelessWidget {
  const _VKQuickMenu({required this.session, required this.current});
  final _PhoneSessionPageState session;
  final VKLayout current;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final layouts = [
      ...session._vkLibrary.layouts.take(4),
      ...session._vkBuiltIns(s),
    ];
    // The layout list scrolls when the menu is taller than the screen.
    return ConstrainedBox(
      key: const ValueKey('vk-quick-menu'),
      constraints: const BoxConstraints(maxWidth: 270),
      child: _VKGlass(
        padding: const EdgeInsets.all(10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: _VKButton(
                    key: const ValueKey('vk-edit-current'),
                    icon: AppIcons.edit,
                    label: s.vkEditCurrent,
                    filled: true,
                    onPressed: () => session._vkEdit(current),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _VKButton(
                    key: const ValueKey('vk-open-library'),
                    icon: AppIcons.gridView,
                    label: s.vkAllLayouts,
                    onPressed: session._vkOpenLibrary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _VKGroup([
              _VKRow(
                title: s.vkShow,
                trailing: ORSwitch(
                  value: session._vkVisible,
                  onChanged: session._vkSetVisible,
                ),
                onTap: () => session._vkSetVisible(!session._vkVisible),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ORSpace.md,
                  4,
                  ORSpace.md,
                  10,
                ),
                child: Row(
                  children: [
                    Text(
                      s.vkOpacity,
                      style: t.body.copyWith(color: Colors.white),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ORSlider(
                        key: const ValueKey('vk-opacity'),
                        min: 0.2,
                        max: 1,
                        value: session._vkOpacity,
                        semanticLabel: s.vkOpacity,
                        onChanged: session._vkSetOpacity,
                      ),
                    ),
                    SizedBox(
                      width: 40,
                      child: Text(
                        '${(session._vkOpacity * 100).round()}%',
                        style: t.label.copyWith(color: _Glass.secondary),
                        textAlign: TextAlign.end,
                      ),
                    ),
                  ],
                ),
              ),
            ]),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 12, 6, 6),
              child: Text(
                s.vkSwitch,
                style: t.caption.copyWith(color: _Glass.secondary),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: _VKGroup([
                  for (final layout in layouts)
                    _VKRow(
                      title: layout.name,
                      selected: layout.id == current.id,
                      trailing: const SizedBox.shrink(),
                      onTap: () => session._vkUse(layout.id),
                    ),
                ]),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Small picture of a layout, for the library cards.
class _VKThumbnail extends StatelessWidget {
  const _VKThumbnail(this.layout, {required this.portrait});
  final VKLayout layout;
  final bool portrait;

  @override
  Widget build(BuildContext context) => AspectRatio(
    aspectRatio: portrait ? 0.62 : 2.1,
    child: LayoutBuilder(
      builder: (context, box) {
        // A phone screen, 780 or 390 wide, shrunk to the card.
        final k = box.maxWidth / (portrait ? 390 : 780);
        return DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(ORRadius.md),
          ),
          child: Stack(
            children: [
              for (final c in layout.resolved(portrait: portrait).controls)
                if (c.type != VKType.handle)
                  Positioned(
                    left: (c.cx * box.maxWidth - c.width * k / 2).clamp(
                      0.0,
                      math.max(0.0, box.maxWidth - c.width * k),
                    ),
                    top: (c.cy * box.maxHeight - c.height * k / 2).clamp(
                      0.0,
                      math.max(0.0, box.maxHeight - c.height * k),
                    ),
                    child: Container(
                      width: c.width * k,
                      height: c.height * k,
                      decoration: BoxDecoration(
                        color: const Color(0x33FFFFFF),
                        borderRadius: BorderRadius.circular(
                          math.min(c.width, c.height) * k / 2,
                        ),
                        border: Border.all(color: const Color(0x66FFFFFF)),
                      ),
                    ),
                  ),
            ],
          ),
        );
      },
    ),
  );
}

enum _VKLayoutAction { use, edit, duplicate, rename, share, delete }

class _VKLibraryPage extends StatefulWidget {
  const _VKLibraryPage({super.key, required this.session});
  final _PhoneSessionPageState session;

  @override
  State<_VKLibraryPage> createState() => _VKLibraryPageState();
}

class _VKLibraryPageState extends State<_VKLibraryPage> {
  _PhoneSessionPageState get session => widget.session;

  Future<String?> _askName(S s, String initial) => showOUDialog<String>(
    context,
    builder: (context) =>
        _VKNameDialog(title: s.vkLayoutName, initial: initial),
  );

  void _store(VKLayout layout) {
    session._vkLibrary.put(layout);
    session._vkSaveLibrary();
    setState(() {});
    session._setState(() {});
  }

  Future<void> _act(S s, VKLayout layout, _VKLayoutAction action) async {
    switch (action) {
      case _VKLayoutAction.use:
        session._vkUse(layout.id);
        session._vkCloseLibrary();
      case _VKLayoutAction.edit:
        session._vkCloseLibrary();
        session._vkUse(layout.id);
        session._vkEdit(layout);
      case _VKLayoutAction.duplicate:
        if (session._vkLibrary.layouts.length >= VKLibrary.maxLayouts) return;
        _store(
          layout.copyWith(
            id: vkNewLayoutId(),
            name: s.vkCopyName(layout.name),
            builtIn: false,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      case _VKLayoutAction.rename:
        final name = await _askName(s, layout.name);
        if (name == null || !mounted) return;
        _store(layout.copyWith(name: name));
      case _VKLayoutAction.share:
        await Clipboard.setData(ClipboardData(text: vkEncodeShared(layout)));
        if (mounted) {
          showOUToast(context, s.vkShared);
        }
      case _VKLayoutAction.delete:
        final ok = await showOUDialog<bool>(
          context,
          builder: (ctx) => ORDialog(
            title: s.vkDeleteTitle,
            width: 340,
            actions: [
              ORButton(
                label: s.cancel,
                variant: ORButtonVariant.ghost,
                onPressed: () => Navigator.pop(ctx, false),
              ),
              ORButton(
                label: s.delete,
                variant: ORButtonVariant.dangerPrimary,
                onPressed: () => Navigator.pop(ctx, true),
              ),
            ],
            child: Text(
              layout.name,
              style: ctx.or.text.bodyStrong.copyWith(color: ctx.or.colors.textPrimary),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
        if (ok != true || !mounted) return;
        session._vkLibrary.remove(layout.id);
        session._vkSaveLibrary();
        if (session._vkLayoutId == layout.id) session._vkUse(vkStandardId);
        setState(() {});
    }
  }

  Future<void> _import(S s) async {
    VKLayout? layout;
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (text != null) layout = vkDecodeShared(text);
    } on PlatformException {
      // Clipboard access can fail.
    }
    if (!mounted) return;
    if (layout == null ||
        session._vkLibrary.layouts.length >= VKLibrary.maxLayouts) {
      showOUToast(context, s.vkImportFailed);
      return;
    }
    _store(
      layout.copyWith(
        id: vkNewLayoutId(),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void _create(S s) {
    session._vkCloseLibrary();
    session._vkEdit(
      VKLayout(id: vkNewLayoutId(), name: s.vkNewName, controls: const []),
      isNew: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final current = session._vkLayout(s).id;
    final layouts = [...session._vkLibrary.layouts, ...session._vkBuiltIns(s)];

    // Cards picture the arrangement the phone shows right now.
    final portrait = !session._landscapeNow;

    Widget card(VKLayout layout) {
      final selected = layout.id == current;
      return Material(
        key: ValueKey('vk-card-${layout.id}'),
        color: Colors.white.withValues(alpha: 0.07),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ORRadius.xl),
          side: BorderSide(
            color: selected ? context.or.colors.accent : Colors.transparent,
            width: 2,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _act(s, layout, _VKLayoutAction.use),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 2, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Center(child: _VKThumbnail(layout, portrait: portrait)),
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            layout.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.bodyStrong.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            selected
                                ? s.vkInUse
                                : layout.builtIn
                                ? s.vkBuiltInTag
                                : s.vkMineTag,
                            style: t.caption.copyWith(
                              color: selected
                                  ? context.or.colors.accent
                                  : _Glass.tertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Builder(
                      builder: (anchor) => ORIconButton(
                        key: ValueKey('vk-card-menu-${layout.id}'),
                        icon: AppIcons.moreHoriz,
                        tooltip: s.more,
                        color: _Glass.secondary,
                        onPressed: () async {
                          final action = await showOUPopover<_VKLayoutAction>(
                            anchor,
                            builder: (ctx) => ORMenuPanel(
                              width: 168,
                              entries: [
                                for (final action in _VKLayoutAction.values)
                                  if (!layout.builtIn ||
                                      action == _VKLayoutAction.use ||
                                      action == _VKLayoutAction.edit ||
                                      action == _VKLayoutAction.duplicate ||
                                      action == _VKLayoutAction.share)
                                    ORMenuItem(
                                      label: s.vkLayoutAction(action.name),
                                      destructive: action == _VKLayoutAction.delete,
                                      onTap: () => Navigator.pop(ctx, action),
                                    ),
                              ],
                            ),
                          );
                          if (action != null && mounted) {
                            await _act(s, layout, action);
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Material(
      key: const ValueKey('vk-library'),
      color: const Color(0xFF141519),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(ORSpace.md, 10, ORSpace.md, 0),
              child: Row(
                children: [
                  _VKIcon(
                    icon: AppIcons.back,
                    tooltip: s.back,
                    onPressed: session._vkCloseLibrary,
                  ),
                  const SizedBox(width: ORSpace.sm),
                  Expanded(
                    child: Text(
                      s.vkLibrary,
                      style: t.headline.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _VKButton(
                    key: const ValueKey('vk-import'),
                    icon: AppIcons.paste,
                    label: s.vkImport,
                    onPressed: () => _import(s),
                  ),
                  const SizedBox(width: ORSpace.sm),
                  _VKButton(
                    key: const ValueKey('vk-new'),
                    icon: AppIcons.add,
                    label: s.vkNew,
                    filled: true,
                    onPressed: () => _create(s),
                  ),
                ],
              ),
            ),
            Expanded(
              child: GridView.extent(
                padding: const EdgeInsets.all(ORSpace.md),
                maxCrossAxisExtent: 220,
                mainAxisSpacing: ORSpace.md,
                crossAxisSpacing: ORSpace.md,
                childAspectRatio: portrait ? 0.72 : 1.35,
                children: [for (final layout in layouts) card(layout)],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VKNameDialog extends StatefulWidget {
  const _VKNameDialog({required this.title, required this.initial});
  final String title, initial;

  @override
  State<_VKNameDialog> createState() => _VKNameDialogState();
}

class _VKNameDialogState extends State<_VKNameDialog> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return ORDialog(
      title: widget.title,
      width: 340,
      actions: [
        ORButton(
          label: s.cancel,
          variant: ORButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        ORButton(
          label: s.save,
          variant: ORButtonVariant.primary,
          onPressed: _submit,
        ),
      ],
      child: ORTextField(
        controller: _name,
        autofocus: true,
        inputFormatters: [LengthLimitingTextInputFormatter(40)],
        onSubmitted: (_) => _submit(),
      ),
    );
  }
}
