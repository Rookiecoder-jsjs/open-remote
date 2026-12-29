// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

enum _SessionPanel {
  controls,
  windows,
  display,
  virtualDisplayCreate,
  stream,
  streamResolution,
  codec,
  localDecode,
  bitrate,
  resolution,
  refreshRate,
  displayScale,
  security,
  peripherals,
  peripheralsKeyboard,
  peripheralsMouse,
  peripheralsGamepad,
  gamepadTest,
  gamepadControls,
  more,
  network,
  toolbar,
  advanced,
  guide,
  system;

  bool get needsLiveStats => switch (this) {
    virtualDisplayCreate ||
    security ||
    peripherals ||
    peripheralsKeyboard ||
    peripheralsMouse ||
    peripheralsGamepad ||
    gamepadTest ||
    gamepadControls ||
    toolbar ||
    advanced ||
    guide ||
    system => false,
    _ => true,
  };

  _SessionPanel get parent => switch (this) {
    streamResolution || codec || localDecode || bitrate => stream,
    virtualDisplayCreate || resolution || refreshRate || displayScale => display,
    peripheralsKeyboard || peripheralsMouse || peripheralsGamepad => peripherals,
    gamepadTest || gamepadControls => peripheralsGamepad,
    network || toolbar || advanced || guide => more,
    _ => controls,
  };

  String title(S s, {bool mac = false}) => switch (this) {
    controls => s.operations,
    windows => s.openSingleWindow,
    display => s.sessionDisplays,
    virtualDisplayCreate => s.addVirtualDisplay,
    stream => s.quality,
    streamResolution => s.streamResolution,
    codec => s.videoCodec,
    localDecode => s.localDecoding,
    bitrate => s.bitrate,
    resolution => mac ? s.desktopResolution : s.currentResolution,
    refreshRate => s.displayRefreshRate,
    displayScale => s.systemScaling,
    security => s.security,
    peripherals => s.peripherals,
    peripheralsKeyboard => s.keyboard,
    peripheralsMouse => s.mouse,
    peripheralsGamepad => s.gamepad,
    gamepadTest => s.gamepadTest,
    gamepadControls => s.gamepadControls,
    more => s.more,
    network => s.networkStatus,
    toolbar => s.toolbarVisibility,
    advanced => s.advancedSession,
    guide => s.controlsGuide,
    system => s.systemActions,
  };
}

/// The operations panel is always dark glass over the remote picture, so it
/// uses translucent white instead of the theme's opaque greys (an opaque
/// divider reads as a black line; tertiary text disappears).
abstract final class _Glass {
  static final secondary = Colors.white.withValues(alpha: 0.7);
  static final tertiary = Colors.white.withValues(alpha: 0.45);
  static final divider = Colors.white.withValues(alpha: 0.12);
}

class _GlassDivider extends StatelessWidget {
  const _GlassDivider({this.indent = 0});
  final double indent;

  @override
  Widget build(BuildContext context) => Container(
    height: 0.5,
    margin: EdgeInsetsDirectional.only(start: indent),
    color: _Glass.divider,
  );
}

/// The square buttons on top of the panel. They share the width when they all
/// fit and scroll otherwise.
class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.children});
  static const _size = 70.0, _gap = ORSpace.sm, _inset = _OperationsSheet._inset;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: _size,
    child: LayoutBuilder(
      builder: (context, box) {
        const padding = EdgeInsets.symmetric(horizontal: _inset);
        final width = children.length * (_size + _gap) - _gap + padding.horizontal;
        if (width <= box.maxWidth) {
          return Padding(
            padding: padding,
            child: Row(
              spacing: _gap,
              children: [for (final child in children) Expanded(child: child)],
            ),
          );
        }
        return ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: padding,
          itemCount: children.length,
          separatorBuilder: (_, _) => const SizedBox(width: _gap),
          itemBuilder: (_, i) => children[i],
        );
      },
    ),
  );
}

class _GamepadDeadZone extends StatelessWidget {
  const _GamepadDeadZone({required this.controller});
  final GamepadController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.or.text;
    final value = controller.profile.deadZone;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        _OperationsSheet._inset,
        ORSpace.sm,
        _OperationsSheet._inset,
        ORSpace.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  S.of(context).gamepadDeadZone,
                  style: t.body.copyWith(color: Colors.white),
                ),
              ),
              Text(
                '${(value * 100).round()}%',
                style: t.mono.copyWith(color: _Glass.secondary),
              ),
            ],
          ),
          Slider(
            key: const ValueKey('gamepad-dead-zone'),
            value: value,
            max: GamepadProfile.maxDeadZone,
            divisions: 30,
            activeColor: context.or.colors.accent,
            inactiveColor: Colors.white24,
            onChanged: (next) => controller.update((p) => p.deadZone = next),
          ),
          Text(
            S.of(context).gamepadDeadZoneHint,
            style: t.caption.copyWith(color: _Glass.secondary),
          ),
        ],
      ),
    );
  }
}

/// What the remote computer would receive, drawn live.
class _GamepadView extends StatelessWidget {
  const _GamepadView({required this.state});
  final ValueListenable<GamepadState> state;

  static const _buttons = [
    GamepadControl.a,
    GamepadControl.b,
    GamepadControl.x,
    GamepadControl.y,
    GamepadControl.lb,
    GamepadControl.rb,
    GamepadControl.ls,
    GamepadControl.rs,
    GamepadControl.back,
    GamepadControl.start,
    GamepadControl.guide,
    GamepadControl.up,
    GamepadControl.down,
    GamepadControl.left,
    GamepadControl.right,
  ];

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final accent = context.or.colors.accent;
    Widget stick(String label, int x, int y) => Column(
      children: [
        Container(
          width: 84,
          height: 84,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: _Glass.tertiary),
          ),
          alignment: Alignment(x / 32767, -y / 32767),
          child: Container(
            width: 18,
            height: 18,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: x == 0 && y == 0 ? _Glass.secondary : accent,
            ),
          ),
        ),
        const SizedBox(height: ORSpace.xs),
        Text(label, style: t.caption.copyWith(color: _Glass.secondary)),
      ],
    );
    Widget trigger(String label, int value) => Expanded(
      child: Row(
        children: [
          Text(label, style: t.caption.copyWith(color: _Glass.secondary)),
          const SizedBox(width: ORSpace.xs),
          Expanded(
            child: LinearProgressIndicator(
              value: value / 255,
              minHeight: 6,
              color: accent,
              backgroundColor: Colors.white24,
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.all(_OperationsSheet._inset),
      child: ValueListenableBuilder(
        valueListenable: state,
        builder: (context, pad, _) => Column(
          spacing: ORSpace.md,
          children: [
            Row(
              children: [
                trigger('LT', pad.lt),
                const SizedBox(width: ORSpace.md),
                trigger('RT', pad.rt),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                stick(s.gamepadLeftStick, pad.lx, pad.ly),
                stick(s.gamepadRightStick, pad.rx, pad.ry),
              ],
            ),
            Wrap(
              spacing: ORSpace.xs,
              runSpacing: ORSpace.xs,
              alignment: WrapAlignment.center,
              children: [
                for (final button in _buttons)
                  Container(
                    key: ValueKey('gamepad-${button.name}'),
                    constraints: const BoxConstraints(minWidth: 36),
                    padding: const EdgeInsets.symmetric(
                      horizontal: ORSpace.sm,
                      vertical: ORSpace.xs,
                    ),
                    decoration: BoxDecoration(
                      color: pad.holds(button) ? accent : Colors.white12,
                      borderRadius: BorderRadius.circular(ORRadius.md),
                    ),
                    child: Text(
                      s.gamepadControl(button),
                      textAlign: TextAlign.center,
                      style: t.caption.copyWith(color: Colors.white),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _OperationsSheet extends StatelessWidget {
  static const _inset = ORSpace.md;

  const _OperationsSheet({
    required this.session,
    required this.onExit,
    required this.onScreenshot,
    required this.onRotate,
    this.side = false,
  });

  final _PhoneSessionPageState session;
  final VoidCallback onExit;
  final VoidCallback onScreenshot;
  final VoidCallback onRotate;
  final bool side;

  static final _noStatsListen = ChangeNotifier();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      session._m,
      session._panel,
      session._colorFeedback,
      session._phaseValue,
      session._displays,
      session._multiScreen,
      session._remoteWindows,
      session._unlock,
      session._mobileInputs,
      session._peripherals,
      session._mobileInput,
      session._keyboardSettings,
      session._immersiveMouse,
      session._gamepad,
    ]),
    builder: (context, _) => ListenableBuilder(
      listenable: session._panel.value.needsLiveStats
          ? session._statsValue
          : _noStatsListen,
      builder: (context, _) => _buildPanel(context),
    ),
  );

  Widget _buildPanel(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final c = context.or.colors;
    final m = session._m;
    final panel = session._panel.value;
    final isControls = panel == _SessionPanel.controls;
    final stats = session._stats;
    final hudStats = session._hudStats;
    final displays = session._displays;

    String? colorDetail(String color, {String? unavailable}) {
      if (session._codecRequest?.color == color) return s.videoColorSwitching;
      final feedback = session._colorFeedback.value;
      return feedback != null && feedback.color == color
          ? feedback.message
          : unavailable;
    }

    final controlsEnabled = session._controlAllowed;
    final displayActionsEnabled = session._phase == RemotePhase.streaming &&
        !displays.busy &&
        !stats.pending &&
        !stats.codecPending &&
        session._qualityChange == null;
    final canManageDisplays = displayActionsEnabled && controlsEnabled;
    final currentDisplay = displays.active;
    final displayResolutions = displays.resolutions(stats);
    final currentResolution = displays.currentResolution(stats);
    final desktopSize = displays.desktopSize(stats);
    final scales = displays.scaleChoices(stats);
    final canChangeMode = canManageDisplays &&
        (currentDisplay?.virtual == true || !stats.usesColorStream);
    final inputs = session._mobileInputs.value;
    final devices = session._peripherals.value;
    final mouse = session._immersiveMouse;
    // Some platforms confirm capture without listing a named mouse.
    final canToggleLock = mouse.canToggle && (mouse.shortcutPaused || mouse.isEffectivelyLocked);
    final mouseStatus = mouse.shortcutPaused
        ? s.immersiveMousePaused
        : mouse.isEffectivelyLocked
        ? s.immersiveMouseLocked
        : s.immersiveMouseNotLocked;
    final latency = stats.rtt == null ? '—' : '${stats.rtt} ms';
    String size(Size? value) => value == null
        ? '—'
        : '${value.width.toInt()} × ${value.height.toInt()}';
    void open(_SessionPanel page) {
      if (page == _SessionPanel.peripherals ||
          page == _SessionPanel.peripheralsKeyboard ||
          page == _SessionPanel.peripheralsMouse ||
          page == _SessionPanel.more) {
        unawaited(session._refreshMobileInputs());
      } else if (page == _SessionPanel.windows) {
        session._remoteWindows.requestList();
      }
      session._panel.value = page;
    }

    Widget group(List<Widget> rows, {bool divided = true}) => Padding(
      padding: EdgeInsets.symmetric(horizontal: isControls ? _inset : 0),
      child: Material(
        color: Colors.white.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(ORRadius.lg + 2),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            for (var i = 0; i < rows.length; i++) ...[
              if (divided && i > 0) const _GlassDivider(indent: _inset),
              rows[i],
            ],
          ],
        ),
      ),
    );

    Widget row(
      String title, {
      IconData? icon,
      Widget? leading,
      String? text,
      String? detail,
      Widget? trailing,
      VoidCallback? onTap,
      bool enabled = true,
      bool? selected,
      bool isAction = false,
      int? titleMaxLines,
    }) {
      final effectiveOnTap = enabled ? onTap : null;
      final foreground = isAction
          ? (enabled && onTap != null ? c.accent : Colors.white)
          : Colors.white;
      final indicator = switch (selected) {
        true => Icon(Icons.check_rounded, size: 18, color: c.accent),
        false => const SizedBox(width: 18),
        null when onTap != null && !isAction && trailing == null => Icon(
          Icons.chevron_right_rounded,
          size: 18,
          color: _Glass.tertiary,
        ),
        null => null,
      };
      Widget dim(Widget child) => AnimatedOpacity(
        duration: ORMotion.fast,
        opacity: enabled ? 1 : OROpacity.disabled,
        child: child,
      );
      final content = Padding(
        padding: const EdgeInsets.symmetric(horizontal: _inset),
        child: LayoutBuilder(
          builder: (context, box) => Row(
            children: [
              Expanded(
                child: dim(
                  Row(
                    children: [
                      if (leading != null) ...[
                        leading,
                        const SizedBox(width: ORSpace.sm),
                      ] else if (icon != null) ...[
                        Icon(icon, size: 22, color: foreground),
                        const SizedBox(width: ORSpace.sm),
                      ],
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: ORSpace.sm,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: t.body.copyWith(color: foreground),
                                maxLines: titleMaxLines,
                                overflow: titleMaxLines == null
                                    ? null
                                    : TextOverflow.ellipsis,
                              ),
                              if (detail != null)
                                Text(
                                  detail,
                                  style: t.caption.copyWith(
                                    color: _Glass.secondary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      if (text != null) ...[
                        const SizedBox(width: ORSpace.sm),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: box.maxWidth * 0.42,
                          ),
                          child: Text(
                            text,
                            style: t.label.copyWith(color: _Glass.secondary),
                            textAlign: TextAlign.end,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (trailing != null || indicator != null)
                const SizedBox(width: ORSpace.sm),
              ?trailing,
              if (indicator != null) dim(indicator),
            ],
          ),
        ),
      );
      const minRowHeight = BoxConstraints(minHeight: 44);
      if (effectiveOnTap == null) {
        final box = ConstrainedBox(constraints: minRowHeight, child: content);
        return enabled ? box : Semantics(enabled: false, child: box);
      }
      return ORPressable(
        onTap: effectiveOnTap,
        selected: selected ?? false,
        builder: (context, state) => ColoredBox(
          color: state.pressed
              ? c.pressed
              : (state.hovered || state.focused ? c.hover : Colors.transparent),
          child: ConstrainedBox(constraints: minRowHeight, child: content),
        ),
      );
    }

    Widget toggle(
      String title,
      bool value,
      ValueChanged<bool>? changed, {
      IconData? icon,
      String? detail,
      VoidCallback? onUnavailableTap,
    }) => Semantics(
      toggled: value,
      enabled: changed != null || onUnavailableTap != null,
      child: row(
        title,
        icon: icon,
        detail: detail,
        enabled: changed != null || onUnavailableTap != null,
        onTap: changed != null
            ? () => changed(!value)
            : onUnavailableTap,
        trailing: ExcludeSemantics(
          child: IgnorePointer(
            child: ORSwitch(value: value, onChanged: changed, useGlass: false),
          ),
        ),
      ),
    );

    Widget choice<T>(
      T value,
      List<ORSegment<T>> segments,
      ValueChanged<T>? change, {
      bool accentSelected = true,
      String? label,
    }) {
      final control = ORSegmented<T>(
        accentSelected: accentSelected,
        value: value,
        segments: segments,
        onChanged: change,
      );
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: _inset,
          vertical: ORSpace.xs,
        ),
        child: label == null
            ? control
            : LayoutBuilder(
                builder: (context, box) => Row(
                  children: [
                    AnimatedOpacity(
                      duration: ORMotion.fast,
                      opacity: change == null ? OROpacity.disabled : 1,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: box.maxWidth * 0.3,
                        ),
                        child: Text(
                          label,
                          style: t.body.copyWith(color: Colors.white),
                        ),
                      ),
                    ),
                    const SizedBox(width: ORSpace.sm),
                    Expanded(child: control),
                  ],
                ),
              ),
      );
    }

    Widget destination(_SessionPanel page, IconData icon, {String? value}) =>
        row(page.title(s), icon: icon, text: value, onTap: () => open(page));

    Widget networkRow(String title, String value) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: _inset,
          vertical: ORSpace.sm,
        ),
        child: LayoutBuilder(
          builder: (context, box) => Row(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: box.maxWidth * 0.4),
                child: Text(title, style: t.body.copyWith(color: Colors.white)),
              ),
              const SizedBox(width: ORSpace.sm),
              Expanded(
                child: Text(
                  value,
                  style: t.label.copyWith(color: _Glass.secondary),
                  textAlign: TextAlign.end,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    void security(VoidCallback action) => session._changeSecurity(action);
    final microphoneEnabled =
        session._micAvailable && controlsEnabled && !session._micChanging;
    final bitrate = m.bitrateBps;
    final streamChoices = streamResolutionChoices(desktopSize, stats.extendedSizes, modes: stats.streamModes);
    final streamLimit = effectiveStreamResolution(m.streamLimit, streamChoices);
    final autoResolution = streamResolutionLabel(null, s, current: stats.size);
    final hdr = stats.colorMode == 'hdr';
    final clipboardEnabled =
        session._clipboard?.syncAvailable == true && controlsEnabled;
    final privacyEnabled = session._canSet('privacy');
    final showPrivacyChoice =
        !session._live ||
        session._hostSupports == null ||
        session._hostSupports!.contains('privacy');
    final showBlurOption =
        !session._live || session._hostSupports?.contains('blur') == true;
    final securityAvailability = session._securityAvailability(s);
    final securityLabel = m.needsAttention
        ? s.securityNeedsAttention
        : s.securityOk;
    final securityColor = m.needsAttention ? const Color(0xFFFF9F0A) : c.online;
    final body = switch (panel) {
      _SessionPanel.controls => [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ORPressable(
              onTap: () => open(_SessionPanel.security),
              semanticLabel: securityLabel,
              builder: (context, state) => ColoredBox(
                color: state.pressed ? c.pressed : Colors.transparent,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ORSpace.lg,
                    _inset,
                    ORSpace.lg,
                    ORSpace.sm,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.shield_rounded,
                        color: securityColor,
                        size: 24,
                      ),
                      const SizedBox(width: ORSpace.sm),
                      Expanded(
                        child: Text(
                          securityLabel,
                          style: t.headline.copyWith(
                            color: m.needsAttention
                                ? securityColor
                                : Colors.white,
                          ),
                        ),
                      ),
                      const Icon(
                        Icons.chevron_right_rounded,
                        color: Colors.white54,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            _QuickActions(
              children: [
                ORActionTile(
                  size: 70,
                  icon: Icons.logout_rounded,
                  label: s.exitRemote,
                  onTap: onExit,
                ),
                if (m.microphoneInToolbar)
                  ORActionTile(
                    size: 70,
                    icon: session._micOn
                        ? Icons.mic_rounded
                        : Icons.mic_off_rounded,
                    label: s.microphone,
                    active: session._micOn,
                    onTap: microphoneEnabled
                        ? () => unawaited(
                            session._setMicrophone(
                              !session._micOn,
                            ),
                          )
                        : null,
                  ),
                if (session._lockPortraitOnExit)
                  ORActionTile(
                    size: 70,
                    icon: Icons.screen_rotation_rounded,
                    label: s.rotateScreen,
                    active: m.landscape,
                    onTap: onRotate,
                  )
                else
                  ORActionTile(
                    size: 70,
                    icon: Icons.monitor_outlined,
                    label: s.switchScreen,
                    onTap: () => open(_SessionPanel.display),
                  ),
                ORActionTile(
                  size: 70,
                  icon: m.sound
                      ? Icons.volume_up_rounded
                      : Icons.volume_off_rounded,
                  label: s.sound,
                  active: m.sound,
                  onTap: () =>
                      m.updateOptions(() => m.sound = !m.sound),
                ),
                ORActionTile(
                  size: 70,
                  icon: Icons.visibility_outlined,
                  label: s.viewOnly,
                  active: m.viewOnly,
                  onTap: () {
                    if (session._needsControlUpgrade) {
                      if (side) {
                        session._closeSidePanel();
                      } else {
                        Navigator.pop(context);
                      }
                    }
                    session._toggleViewOnly();
                  },
                ),
                ORActionTile(
                  size: 70,
                  icon: Icons.screenshot_outlined,
                  label: s.screenshot,
                  onTap: onScreenshot,
                ),
              ],
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ORSpace.lg,
            ORSpace.xs,
            ORSpace.lg,
            0,
          ),
          child: Text(
            s.operations,
            style: t.headline.copyWith(
              color: Colors.white.withValues(alpha: 0.6),
            ),
          ),
        ),
        group([
          row(
            s.vkTitle,
            icon: Icons.sports_esports_outlined,
            text: session._vkVisible
                ? session._vkLayout(s).name
                : s.vkHiddenState,
            enabled: controlsEnabled,
            onTap: () {
              if (side) {
                session._closeSidePanel();
              } else {
                Navigator.pop(context);
              }
              session._vkOpenLibrary();
            },
          ),
        ]),
        group([
          choice<bool>(
            m.touchMode,
            [
              ORSegment(value: true, label: s.screenTouch),
              ORSegment(value: false, label: s.mousePointer),
            ],
            controlsEnabled
                ? (value) => m.updateOptions(() => m.touchMode = value)
                : null,
          ),
          if (m.touchMode && session._hostSupportsNativeTouch) ...[
            const _GlassDivider(indent: _inset),
            toggle(
              s.nativeMultiTouch,
              m.nativeTouch,
              controlsEnabled
                  ? (value) => m.updateOptions(() => m.nativeTouch = value)
                  : null,
              detail: s.nativeMultiTouchHint,
            ),
          ],
          if (!m.touchMode) ...[
            choice<bool>(
              m.drawCursorLocally,
              [
                ORSegment(value: true, label: s.cursorOnController),
                ORSegment(value: false, label: s.cursorOnHost),
              ],
              controlsEnabled
                  ? (value) => m.updateOptions(() => m.drawCursorLocally = value)
                  : null,
            ),
            if (controlsEnabled && m.drawCursorLocally && m._cursorShape != null)
              Text(
                s.cursorStyleSynced,
                style: t.caption.copyWith(color: _Glass.secondary),
              ),
          ],
        ], divided: false),
        group([
          if (session._remoteWindows.available)
            row(
              s.openSingleWindow,
              icon: Icons.open_in_new_rounded,
              text: session._remoteWindows.activeMobileStream?.appName,
              enabled: session._live,
              onTap: () => open(_SessionPanel.windows),
            ),
          destination(
            _SessionPanel.display,
            Icons.monitor_outlined,
            value: currentDisplay == null ? null : displays.label(s, currentDisplay),
          ),
          destination(
            _SessionPanel.stream,
            Icons.tune_rounded,
            value: stats.size == null ? null : size(stats.size),
          ),
          destination(_SessionPanel.security, Icons.shield_outlined),
          destination(_SessionPanel.peripherals, Icons.usb_rounded),
          destination(_SessionPanel.more, Icons.more_horiz_rounded),
          destination(_SessionPanel.system, Icons.power_settings_new_rounded),
        ]),
      ],
      _SessionPanel.display => [
        if (session._multiScreen.available)
          group([
            row(s.singleScreen, selected: session._multiScreen.mode == MultiScreenMode.single,
                onTap: () => session._chooseMultiScreen(MultiScreenMode.single)),
            row(s.mergeScreens, selected: session._multiScreen.mode == MultiScreenMode.merged,
                onTap: () => session._chooseMultiScreen(MultiScreenMode.merged)),
          ]),
        if (session._multiScreen.pending)
          ORLoadingState(
            padding: const EdgeInsets.symmetric(vertical: ORSpace.sm),
            size: 22,
            strokeWidth: 2,
            message: s.loadingSwitchingDisplay,
          ),
        group([
          row(
            s.physicalDisplays,
            detail: displays.screens.any((display) => display.canSetPrimary)
                ? s.primaryDisplaySessionHint
                : null,
          ),
          if (!displays.ready)
            if (!session._live ||
                session._phase == RemotePhase.failed ||
                session._phase == RemotePhase.ended ||
                displays.listTimedOut)
              row(s.remoteDisplaysUnavailable)
            else
              row(s.readingRemoteDisplays),
          if (displays.listTimedOut &&
              (session._phase == RemotePhase.connecting || session._phase == RemotePhase.preparingVideo))
            row(
              s.remoteDisplayReconnect,
              isAction: true,
              onTap: () => unawaited(session._retryViewer()),
            ),
          for (final display in displays.screens)
            Semantics(
              key: ValueKey('remote-display-${display.id}'),
              selected: display.id == currentDisplay?.id,
              child: row(
                displays.label(s, display),
                titleMaxLines: 1,
                selected: display.id == currentDisplay?.id,
                onTap: displayActionsEnabled && display.id != currentDisplay?.id
                    ? () => displays.select(display)
                    : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (display.primary)
                      Text(
                        s.primaryDisplayShort,
                        style: t.label.copyWith(color: _Glass.secondary),
                      )
                    else if (display.canSetPrimary)
                      Tooltip(
                        message: s.primaryDisplaySessionHint,
                        child: ORButton(
                          label: s.setPrimaryDisplayShort,
                          variant: ORButtonVariant.ghost,
                          size: ORButtonSize.small,
                          onPressed: canManageDisplays
                              ? () => displays.setPrimary(display)
                              : null,
                        ),
                      ),
                    if (display.virtual && display.canRemove)
                      ORIconButton(
                        icon: Icons.close_rounded,
                        tooltip: s.closeVirtualDisplay,
                        size: 44,
                        iconSize: 18,
                        onPressed: canManageDisplays
                            ? () => displays.remove(display)
                            : null,
                      ),
                  ],
                ),
              ),
            ),
          if (displays.capacity > 0)
            row(
              s.addVirtualDisplay,
              icon: Icons.add_rounded,
              isAction: true,
              enabled: canManageDisplays && displays.canAdd,
              onTap: () => open(_SessionPanel.virtualDisplayCreate),
            ),
          if (displays.showProgress)
            ORLoadingState(
              padding: const EdgeInsets.symmetric(vertical: ORSpace.sm),
              size: 22,
              strokeWidth: 2,
              message: s.loadingSwitchingDisplay,
            ),
          if (currentDisplay != null || displayResolutions.isNotEmpty)
            row(
              displays.mac ? s.desktopResolution : s.currentResolution,
              text: size(desktopSize),
              enabled:
                  canChangeMode &&
                  (displayResolutions.isNotEmpty ||
                      currentDisplay?.canResize == true),
              onTap: () => open(_SessionPanel.resolution),
            ),
          if (currentDisplay != null || displayResolutions.isNotEmpty)
            row(
              s.displayRefreshRate,
              text: displays.refreshMilliHz == null
                  ? '—'
                  : VirtualDisplayMode.refreshLabel(displays.refreshMilliHz!),
              enabled:
                  canChangeMode &&
                  currentResolution?.refreshRates.isNotEmpty == true,
              onTap: () => open(_SessionPanel.refreshRate),
            ),
          if (scales.isNotEmpty)
            row(
              s.systemScaling,
              text: displays.selectedScaleLabel(s, scales),
              enabled: displays.mac ? canChangeMode : canManageDisplays,
              onTap: () => open(_SessionPanel.displayScale),
            ),
        ]),
      ],
      _SessionPanel.virtualDisplayCreate => [
        VirtualDisplayEditor(
          creating: true,
          darkGlass: true,
          controllerDisplay: detectControllerDisplay(context),
          supportedScales: displays.supportedVirtualScales(),
          recommendedScale: displays.recommendedVirtualScale(),
          isWindowsHost: !displays.mac,
          advertisedModes: displays.advertisedVirtualSizes(),
          onCancel: () => open(panel.parent),
          onApply: (selection) {
            displays.add(selection.pixels, scalePercent: selection.scalePercent);
            open(panel.parent);
          },
        ),
      ],
      _SessionPanel.stream => [
        group([
          row(
            s.streamResolution,
            detail: streamResolutionLabel(streamLimit, s, current: hudStats.size),
            enabled: stats.formatReady,
            onTap: () => open(_SessionPanel.streamResolution),
          ),
          row(
            s.bitrate,
            detail: bitrate == null ? s.auto : s.bitrateLimit(bitrateMbps(bitrate)),
            enabled: session._qualityReady,
            onTap: () => open(_SessionPanel.bitrate),
          ),
          row(
            s.videoCodec,
            text: stats.codecPending ? '…' : videoCodecLabel(stats.codec, s),
            enabled: !hdr && stats.codecOptions.isNotEmpty,
            onTap: () => open(_SessionPanel.codec),
          ),
          if (VideoChoice.supportsSoftwareDecode)
            row(
              s.localDecoding,
              text: session._softwareDecode
                  ? s.softwareDecodeTag
                  : s.hardwareDecoding,
              enabled:
                  (!session._live || session._phase == RemotePhase.streaming) &&
                  !displays.busy,
              onTap: () => open(_SessionPanel.localDecode),
            ),
        ]),
        if (session._phase == RemotePhase.streaming &&
            (stats.codecOptions.isNotEmpty || session._trueColorHardware != null))
          ...[
            group([
              Semantics(
                key: const ValueKey('phone-true-color-row'),
                liveRegion: true,
                child: () {
                  final tcActive = !hdr && stats.colorMode == 'rgb';
                  final tcAvailable =
                      !hdr &&
                      (tcActive
                          ? stats.canSelectCodec('normal')
                          : stats.canSelectCodec('h265-444'));
                  return toggle(
                    '${s.trueColor} 4:4:4',
                    tcActive,
                    tcAvailable
                        ? (on) => session._setVideoCodec(
                            on ? 'h265-444' : 'normal',
                            feedbackColor: 'h265-444',
                          )
                        : null,
                    detail: colorDetail(
                      'h265-444',
                      unavailable: tcAvailable
                          ? null
                          : colorUnavailableDetail(
                              feature: ColorFeature.hevc444,
                              hdrActive: hdr,
                              viewer: stats.viewerColorDiagnostics,
                              host: stats.hostColorDiagnostics,
                              zh: s.isZh,
                              fallback: session._trueColorUnavailable(s),
                            ),
                    ),
                  );
                }(),
              ),
              Semantics(
                key: const ValueKey('phone-hdr-row'),
                liveRegion: true,
                child: () {
                  final hdrAvailable =
                      hdr
                          ? stats.canSelectCodec(stats.sdrColor)
                          : stats.canSelectCodec('h265-hdr');
                  return toggle(
                    'HDR',
                    hdr,
                    hdrAvailable
                        ? (on) => session._setVideoCodec(
                            on ? 'h265-hdr' : stats.sdrColor,
                            feedbackColor: 'h265-hdr',
                          )
                        : null,
                    detail: colorDetail(
                      'h265-hdr',
                      unavailable: hdrAvailable
                          ? null
                          : colorUnavailableDetail(
                              feature: ColorFeature.hevcHdr,
                              hdrActive: false,
                              viewer: stats.viewerColorDiagnostics,
                              host: stats.hostColorDiagnostics,
                              zh: s.isZh,
                              fallback: s.hdrUnavailable,
                            ),
                    ),
                  );
                }(),
              ),
            ]),
            group([
              row(
                s.codecAndDisplayCapabilities,
                onTap: () {
                  if (side) {
                    session._closeSidePanel();
                  } else {
                    Navigator.pop(context);
                  }
                  unawaited(session._openVideoCapabilitiesPage());
                },
              ),
            ]),
          ],
        if (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.android)
          group([
            toggle(s.smoothPlayback, m.smooth, (value) {
              m.updateOptions(() => m.smooth = value);
              unawaited(session._viewer?.setSmooth(value));
            }),
          ]),
      ],
      _SessionPanel.streamResolution => [
        group([
          for (final limit in [null, ...streamMenuChoices(desktopSize, stats)])
            row(
              limit == null ? autoResolution : resolutionLabel(limit),
              selected: streamLimit == limit,
              enabled: limit == null || streamSelectable(limit, stats),
              detail: limit == null ? null : streamDisabledReason(limit, stats, s),
              trailing: limit != null && experimentalStreamSize(limit)
                  ? ORTag(label: s.experimentalStreamTag) : null,
              onTap: () {
                m.updateOptions(() => m.streamLimit = limit);
                open(panel.parent);
              },
            ),
        ]),
      ],
      _SessionPanel.codec => [
        group([
          for (final codec in stats.codecMenuChoices)
            () {
              final unsupported = stats.codecUnsupported(codec);
              final selectable =
                  !hdr &&
                  stats.canSelectCodec(codec) &&
                  session._qualityChange == null;
              final base = splitVideoChoice(codec).$1;
              return row(
                videoEncoderLabel(codec, s),
                selected: !stats.usesColorStream && stats.codecPreference == codec,
                enabled: selectable,
                detail: unsupported
                    ? shortMenuUnavailableReason(
                        capability: VideoCapability.fromCodec(base),
                        hdrActive: hdr,
                        viewer: stats.viewerColorDiagnostics,
                        host: stats.hostColorDiagnostics,
                        zh: s.isZh,
                        fallback: s.unsupportedOnRemote,
                      )
                    : null,
                trailing: unsupported
                    ? null
                    : stats.softwareCodecs.contains(base) ||
                            stats.codecEncoders.isEmpty &&
                                stats.codecOptions[codec] == true
                        ? Padding(
                            padding: const EdgeInsets.only(right: ORSpace.sm),
                            child: stats.softwareCodecs.contains(base)
                                ? ORTag(label: s.softwareDecodeTag)
                                : ORTag(label: s.hardwareEncoderTag, accent: true),
                          )
                        : null,
                onTap: selectable
                    ? () {
                        session._setVideoCodec(codec);
                        open(panel.parent);
                      }
                    : null,
              );
            }(),
        ]),
      ],
      _SessionPanel.localDecode => [
        group([
          row(
            s.hardwareDecodeRecommended,
            selected: !session._softwareDecode,
            onTap: () {
              session._setSoftwareDecode(false);
              open(panel.parent);
            },
          ),
          row(
            s.softwareDecodeCpu,
            detail: s.softwareDecodeHint,
            selected: session._softwareDecode,
            onTap: () {
              session._setSoftwareDecode(true);
              open(panel.parent);
            },
          ),
        ]),
      ],
      _SessionPanel.bitrate => [
        group([
          row(
            s.auto,
            selected: bitrate == null,
            onTap: () {
              m.updateOptions(() => m.bitrateBps = null);
              open(panel.parent);
            },
          ),
          row(
            s.custom,
            selected: bitrate != null,
            onTap: () async {
              final selected = await showBitrateDialog(
                context,
                maximum: stats.maxBitrate,
                current: bitrate,
              );
              if (selected == null || !context.mounted || !session.mounted) return;
              m.updateOptions(() => m.bitrateBps = selected);
              open(panel.parent);
            },
          ),
        ]),
      ],
      _SessionPanel.resolution => [
        if (currentDisplay case final display?
            when display.virtual && display.canResize)
          VirtualDisplayEditor(
            creating: false,
            darkGlass: true,
            controllerDisplay: detectControllerDisplay(context),
            initialPixels: desktopSize,
            initialScalePercent: displays.mac
                ? (display.systemScale ?? 100)
                : (display.scale ?? display.recommendedScale),
            supportedScales: displays.supportedVirtualScales(display),
            recommendedScale: displays.recommendedVirtualScale(display),
            isWindowsHost: !displays.mac,
            advertisedModes: displays.advertisedVirtualSizes(display),
            display: display,
            onCancel: () => open(panel.parent),
            onApply: (selection) {
              final applied = displays.chooseVirtualSelection(
                context,
                display,
                pixels: selection.pixels,
                scalePercent: selection.scalePercent,
              );
              if (applied && context.mounted) open(panel.parent);
            },
          )
        else if (displayResolutions.isNotEmpty)
          PhysicalResolutionPreviewEditor(
            choices: displayResolutions,
            currentPixels: desktopSize,
            controllerDisplay: detectControllerDisplay(context),
            darkGlass: true,
            onApply: (choice) async {
              final applied = await displays.chooseResolution(
                context,
                choice,
                session.setDisplayMode,
              );
              if (applied && context.mounted) open(panel.parent);
            },
          ),
      ],
      _SessionPanel.refreshRate => [
        if (currentResolution case final choice?)
          group([
            for (final rate in choice.refreshRates)
              row(
                VirtualDisplayMode.refreshLabel(rate),
                selected: displays.refreshMilliHz == rate,
                enabled: canChangeMode,
                onTap: displays.refreshMilliHz != rate
                    ? () {
                        displays.applyResolution(choice, rate, session.setDisplayMode);
                        open(panel.parent);
                      }
                    : null,
              ),
          ]),
      ],
      _SessionPanel.displayScale => [
        group([
          for (final scale in scales)
            row(
              displays.scaleLabel(s, scale),
              selected: scale.selected,
              enabled: displays.mac ? canChangeMode : canManageDisplays,
              onTap: displays.canSetScale(scale)
                  ? () {
                      displays.applyScale(scale, session.setDisplayMode);
                      open(panel.parent);
                    }
                  : null,
            ),
        ]),
      ],
      _SessionPanel.security => [
        if (securityAvailability != null)
          group([row(securityAvailability, icon: Icons.info_outline)]),
        if (session._unlock.applicable)
          group([
            row(
              s.autoUnlock,
              icon: Icons.lock_open_outlined,
              text: session._unlock.label(s),
              enabled: controlsEnabled,
              onTap: () => session._unlock.show(context),
            ),
            if (session._unlock.offersVerification)
              row(
                s.twoFactor,
                icon: Icons.fingerprint,
                text: session._unlock.verificationLabel(s),
                enabled: controlsEnabled,
                onTap: () => session._unlock.show(context),
              ),
          ]),
        group([
          row(
            s.privacyModeMenu,
            icon: Icons.visibility_off_outlined,
            enabled: privacyEnabled,
            text: showPrivacyChoice
                ? null
                : switch (m.privacyMode) {
                    'black' => s.blackScreen,
                    'blur' => s.blurScreen,
                    _ => s.off,
                  },
          ),
          if (showPrivacyChoice)
            choice<String>(
              m.privacyMode,
              [
                ORSegment(value: 'off', label: s.off),
                ORSegment(value: 'black', label: s.blackScreen),
                if (showBlurOption)
                  ORSegment(value: 'blur', label: s.blurScreen),
              ],
              privacyEnabled
                  ? (value) => security(() {
                      m.privacyMode = value;
                      m.privacyScreen = value != 'off';
                    })
                  : null,
            ),
          toggle(
            s.sessionLockOnExit,
            m.lockOnEnd,
            session._canSet('lock')
                ? (value) => security(() => m.lockOnEnd = value)
                : null,
            icon: Icons.lock_outline,
          ),
          toggle(
            s.muteRunning,
            m.muteRemote,
            session._canSet('mute')
                ? (value) => security(() => m.muteRemote = value)
                : null,
            icon: Icons.volume_off_outlined,
          ),
          toggle(
            s.sessionRestoreSoundOnExit,
            m.restoreSound,
            session._canSet('mute') || session._canSet('volume')
                ? (value) => security(() => m.restoreSound = value)
                : null,
          ),
        ]),
        group([
          toggle(
            s.syncClipboard,
            m.syncClipboard,
            clipboardEnabled ? session._setClipboardSync : null,
            icon: Icons.content_paste_rounded,
          ),
        ]),
      ],
      _SessionPanel.peripherals => [
        group([
          destination(
            _SessionPanel.peripheralsKeyboard,
            Icons.keyboard_alt_outlined,
            value: session._peripherals.value.primaryKeyboardName ?? s.noneConnected,
          ),
          destination(
            _SessionPanel.peripheralsMouse,
            Icons.mouse_outlined,
            value: devices.primaryMouseName ?? (canToggleLock ? mouseStatus : s.noneConnected),
          ),
          destination(
            _SessionPanel.peripheralsGamepad,
            AppIcons.gamepad,
            value: session._gamepad.active?.name ?? s.noneConnected,
          ),
          toggle(
            s.forwardHardware,
            m.forwardHardware,
            controlsEnabled
                ? (value) {
                    if (!value) session._releaseAllInput();
                    m.updateOptions(() => m.forwardHardware = value);
                  }
                : null,
          ),
        ]),
        group([
          toggle(
            s.microphone,
            session._micOn,
            microphoneEnabled
                ? (value) => unawaited(session._setMicrophone(value))
                : null,
            icon: Icons.mic_none_outlined,
            detail: session._micInstalling
                ? s.micInstallOnHost(
                    downloading: session._micDownloading,
                    windows: session._remote?.platform == 'windows',
                    linux: session._remote?.platform == 'linux',
                  )
                : (session._micAvailable
                      ? null
                      : session._remote?.platform == 'linux'
                      ? s.micLinuxUnsupported
                      : s.micUnsupported),
          ),
          toggle(
            s.addMicrophoneToToolbar,
            m.microphoneInToolbar,
            controlsEnabled
                ? (value) =>
                      m.updateOptions(() => m.microphoneInToolbar = value)
                : null,
            detail: s.showMicInQuickBarHint,
          ),
        ]),
      ],
      _SessionPanel.peripheralsGamepad => [
        group([
          if (session._gamepad.active case final pad?)
            row(
              pad.name,
              icon: AppIcons.gamepad,
              titleMaxLines: 1,
              detail: s.gamepadStatus(
                session._gamepad.link,
                session._gamepad.error,
              ),
            )
          else
            Padding(
              key: const ValueKey('peripherals-gamepad-empty'),
              padding: const EdgeInsets.symmetric(
                horizontal: _inset,
                vertical: ORSpace.lg,
              ),
              child: Column(
                children: [
                  Icon(AppIcons.gamepad, size: 28, color: _Glass.secondary),
                  const SizedBox(height: ORSpace.sm),
                  Text(
                    s.noGamepadConnected,
                    style: t.bodyStrong.copyWith(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: ORSpace.xs),
                  Text(
                    s.noGamepadConnectedHint(
                      ios: defaultTargetPlatform == TargetPlatform.iOS,
                    ),
                    style: t.caption.copyWith(color: _Glass.secondary),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          if (session._gamepad.active != null &&
              session._gamepad.link == GamepadLink.driverMissing)
            row(
              s.gamepadInstallDriver,
              isAction: true,
              detail: s.gamepadInstallDriverHint,
              enabled: controlsEnabled,
              onTap: () => session._gamepad.retry(install: true),
            ),
          if (session._gamepad.active != null &&
              session._gamepad.link == GamepadLink.failed)
            row(
              s.retry,
              isAction: true,
              enabled: controlsEnabled,
              onTap: session._gamepad.retry,
            ),
          toggle(
            s.gamepadEnabled,
            session._gamepad.enabled,
            session._gamepad.setEnabled,
            detail: s.gamepadEnabledHint,
          ),
        ]),
        if (session._gamepad.active != null) ...[
          if (session._gamepad.limited)
            group([
              row(
                s.gamepadLimited,
                icon: Icons.info_outline_rounded,
                detail: s.gamepadLimitedHint,
              ),
            ]),
          group([
            destination(
              _SessionPanel.gamepadTest,
              Icons.sports_esports_outlined,
            ),
            destination(
              _SessionPanel.gamepadControls,
              Icons.swap_horiz_rounded,
              value: session._gamepad.profile.custom.isEmpty
                  ? s.gamepadDefault
                  : s.gamepadCustom,
            ),
          ]),
          group([
            toggle(
              s.gamepadSwapFaceButtons,
              session._gamepad.profile.swapFaceButtons,
              (value) =>
                  session._gamepad.update((p) => p.swapFaceButtons = value),
              detail: s.gamepadSwapFaceButtonsHint,
            ),
            toggle(
              s.gamepadRumble,
              session._gamepad.profile.rumble,
              (value) => session._gamepad.update((p) => p.rumble = value),
            ),
            _GamepadDeadZone(controller: session._gamepad),
          ]),
        ],
      ],
      _SessionPanel.gamepadTest => [
        group([_GamepadView(state: session._gamepad.live)]),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: _inset),
          child: Text(
            s.gamepadTestHint,
            style: t.caption.copyWith(color: _Glass.secondary),
          ),
        ),
      ],
      _SessionPanel.gamepadControls => [
        group([
          for (final control in GamepadControl.values)
            row(
              s.gamepadControl(control),
              text: session._gamepad.capturing == control
                  ? s.gamepadCapture(control)
                  : session._gamepad.profile.custom.containsKey(control)
                  ? s.gamepadCustom
                  : session._gamepad.sourceOf(control) == null
                  ? s.gamepadNoSource
                  : s.gamepadDefault,
              selected: session._gamepad.capturing == control ? true : null,
              onTap: session._gamepad.active == null
                  ? null
                  : () => session._gamepad.capture(
                      session._gamepad.capturing == control ? null : control,
                    ),
            ),
        ]),
        group([
          row(
            s.gamepadResetControls,
            isAction: true,
            enabled: session._gamepad.profile.custom.isNotEmpty,
            onTap: session._gamepad.resetControls,
          ),
        ]),
      ],
      _SessionPanel.peripheralsMouse => [
        group([
          if (devices.hasMouse || canToggleLock) ...[
            for (final name in devices.hasMouse ? devices.mice.map((m) => m.name) : [s.mouse])
              row(
                name,
                icon: Icons.mouse_outlined,
                text: session._mobileInput.immersiveMouse ? mouseStatus : null,
              ),
            if (canToggleLock)
              row(
                mouse.shortcutPaused ? s.immersiveMouseResumeAction : s.immersiveMousePauseAction,
                icon: mouse.shortcutPaused ? Icons.lock_outline_rounded : Icons.lock_open_rounded,
                isAction: true,
                onTap: session._togglePointerCapture,
              ),
          ] else
            Padding(
              key: const ValueKey('peripherals-mouse-empty'),
              padding: const EdgeInsets.symmetric(
                horizontal: _inset,
                vertical: ORSpace.lg,
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.mouse_outlined,
                    size: 28,
                    color: _Glass.secondary,
                  ),
                  const SizedBox(height: ORSpace.sm),
                  Text(
                    s.noMouseConnected,
                    style: t.bodyStrong.copyWith(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: ORSpace.xs),
                  Text(
                    s.noMouseConnectedHint,
                    style: t.caption.copyWith(color: _Glass.secondary),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
        ]),
        group([
          toggle(
            s.immersiveMouse,
            session._mobileInput.immersiveMouse,
            (value) => session._mobileInput.update(
              () => session._mobileInput.immersiveMouse = value,
            ),
            icon: Icons.center_focus_strong_outlined,
            detail: s.immersiveMouseHint,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              _inset,
              ORSpace.sm,
              _inset,
              ORSpace.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.speed_rounded,
                      size: 19,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                    const SizedBox(width: ORSpace.sm),
                    Expanded(
                      child: Text(
                        s.mouseSensitivity,
                        style: t.body.copyWith(color: Colors.white),
                      ),
                    ),
                    Text(
                      '${session._mobileInput.mouseSensitivity.toStringAsFixed(1)}×',
                      style: t.mono.copyWith(color: _Glass.secondary),
                    ),
                  ],
                ),
                Slider(
                  key: const ValueKey('mouse-sensitivity-slider'),
                  value: session._mobileInput.mouseSensitivity,
                  min: MobileInputSettings.minSensitivity,
                  max: MobileInputSettings.maxSensitivity,
                  divisions: 28,
                  activeColor: c.accent,
                  inactiveColor: Colors.white24,
                  onChanged: (value) => session._mobileInput.update(
                    () => session._mobileInput.mouseSensitivity =
                        (value * 10).round() / 10.0,
                  ),
                ),
              ],
            ),
          ),
        ]),
      ],
      _SessionPanel.peripheralsKeyboard => [
        group([
          if (session._peripherals.value.hasKeyboard)
            for (final kb in session._peripherals.value.keyboards)
              row(
                kb.name,
                icon: Icons.keyboard_alt_outlined,
                text: switch (kb.detectedLayout) {
                  'macos' => s.layoutMac,
                  'windows' => s.layoutPc,
                  _ => null,
                },
              )
          else
            Padding(
              key: const ValueKey('peripherals-keyboard-empty'),
              padding: const EdgeInsets.symmetric(
                horizontal: _inset,
                vertical: ORSpace.lg,
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.keyboard_alt_outlined,
                    size: 28,
                    color: _Glass.secondary,
                  ),
                  const SizedBox(height: ORSpace.sm),
                  Text(
                    s.noKeyboardConnected,
                    style: t.bodyStrong.copyWith(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: ORSpace.xs),
                  Text(
                    s.noKeyboardConnectedHint,
                    style: t.caption.copyWith(color: _Glass.secondary),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
        ]),
        group([
          choice<ExternalKeyboardLayout>(
            session._mobileInput.keyboardLayout,
            [
              ORSegment(value: ExternalKeyboardLayout.auto, label: s.layoutAuto),
              ORSegment(value: ExternalKeyboardLayout.pc, label: s.layoutPc),
              ORSegment(value: ExternalKeyboardLayout.mac, label: s.layoutMac),
            ],
            (value) => session._mobileInput.update(
              () => session._mobileInput.keyboardLayout = value,
            ),
            label: s.externalKeyboardLayout,
          ),
          row(
            s.keyMappingSettings,
            icon: Icons.swap_horiz_rounded,
            detail: s.keyMappingSettingsHint,
            onTap: () => unawaited(
              session._openSharedKeyboardSettings(context, side: side),
            ),
          ),
        ]),
        if (defaultTargetPlatform == TargetPlatform.android) ...[
          group([
            toggle(
              s.rightCtrlSubstitute(session._remoteIsMac),
              session._mobileInput.androidRightCtrlAsMeta,
              (value) => session._mobileInput.update(
                () => session._mobileInput.androidRightCtrlAsMeta = value,
              ),
              icon: Icons.keyboard_command_key_rounded,
              detail: s.androidKeySubstitutionsHint,
            ),
            toggle(
              s.rightAltAsEscape,
              session._mobileInput.androidRightAltAsEscape,
              (value) => session._mobileInput.update(
                () => session._mobileInput.androidRightAltAsEscape = value,
              ),
            ),
          ]),
          group([
            toggle(
              s.fullKeyboardControl,
              session._mobileInput.fullKeyboardControl &&
                  session._peripherals.value.accessibilityEnabled,
              (value) {
                if (!value) {
                  session._mobileInput.update(
                    () => session._mobileInput.fullKeyboardControl = false,
                  );
                } else if (session._peripherals.value.accessibilityEnabled) {
                  session._mobileInput.update(
                    () => session._mobileInput.fullKeyboardControl = true,
                  );
                } else {
                  unawaited(session._showAccessibilityDisclosure(context));
                }
              },
              icon: Icons.accessibility_new_rounded,
              detail: s.fullKeyboardControlHint,
            ),
            row(
              s.accessibilityStatusLabel,
              text: session._peripherals.value.accessibilityEnabled
                  ? s.twoFactorOn
                  : s.twoFactorOff,
              onTap: () => unawaited(
                session._peripherals.value.accessibilityEnabled
                    ? session._openAccessibilitySettings()
                    : session._showAccessibilityDisclosure(context),
              ),
            ),
          ]),
        ],
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ORSpace.xs),
          child: Text(
            s.hardwareKeyboardTip,
            style: t.caption.copyWith(color: _Glass.secondary),
          ),
        ),
      ],
      _SessionPanel.more => [
        group([
          row(
            s.fileTransfer,
            icon: Icons.drive_file_move_outlined,
            enabled: controlsEnabled && session.widget.onFiles != null,
            onTap: session.widget.onFiles == null
                ? null
                : () => unawaited(session._openFiles(context, side: side)),
          ),
          destination(
            _SessionPanel.network,
            Icons.network_check_rounded,
            value: latency,
          ),
          if (session._remote?.isLan != true) toggle(
            s.relay,
            session._relayOnly,
            session._live
                ? (value) => unawaited(session._setRelay(value))
                : null,
            icon: Icons.swap_horiz_rounded,
            detail: s.relayReconnect,
          ),
          row(
            s.pictureInPicture,
            icon: Icons.picture_in_picture_alt_outlined,
            enabled:
                inputs['pip'] == true &&
                !session._showHDR &&
                session._videoSize != null,
            onTap: () => unawaited(session._enterPictureInPicture(context, side)),
          ),
        ]),
        group([
          destination(_SessionPanel.toolbar, Icons.space_dashboard_outlined),
          destination(_SessionPanel.advanced, Icons.tune_rounded),
          destination(_SessionPanel.guide, Icons.help_outline_rounded),
        ]),
      ],
      _SessionPanel.network => [
        group([
          networkRow(s.latency, latency),
          networkRow(s.channel, sessionChannelLabel(s, hudStats) ?? '—'),
          if (inputs['network'] case final String network)
            networkRow(s.network, network),
          networkRow(
            s.frameRate,
            hudStats.fps == null ? '—' : '${hudStats.fps!.round()} fps',
          ),
          networkRow(
            s.bandwidth,
            hudStats.kbps == null
                ? '—'
                : '${(hudStats.kbps! / 1000).toStringAsFixed(2)} Mbps',
          ),
          networkRow(
            s.loss,
            hudStats.loss == null ? '—' : '${hudStats.loss!.toStringAsFixed(1)}%',
          ),
          networkRow(
            s.frameLatency,
            sessionFrameLatencyDetail(s, hudStats),
          ),
          networkRow(s.resolution, size(hudStats.size)),
          if (hudStats.encoder case final encoder?) networkRow(s.encoder, encoder),
          if (hudStats.decoder case final decoder?) networkRow(s.decoder, decoder),
          if (hudStats.displayMode case final mode?)
            networkRow(s.displayMode, sessionDisplayModeLabel(s, mode)),
          if (sessionRefreshRateLabel(s, hudStats) case final refresh?)
            networkRow(s.refreshRate, refresh),
        ]),
      ],
      _SessionPanel.toolbar => [
        group([
          for (final (id, label) in [
            ('always', s.toolbarAlways),
            ('mapping', s.toolbarWhileMapping),
            ('external', s.toolbarExternal),
            ('hidden', s.toolbarHidden),
          ])
            row(
              label,
              selected: m.toolbarVisibility == id,
              onTap: () => m.updateOptions(() => m.toolbarVisibility = id),
            ),
        ]),
      ],
      _SessionPanel.advanced => [
        group([
          toggle(
            s.avoidObstructions,
            m.avoidObstructions,
            (value) => m.updateOptions(() => m.avoidObstructions = value),
            icon: Icons.fit_screen_outlined,
          ),
          toggle(
            s.perfInfo,
            m.stats,
            (value) => m.updateOptions(() => m.stats = value),
            icon: Icons.monitor_heart_outlined,
          ),
          row(
            s.fitRemotePicture,
            icon: Icons.fit_screen_outlined,
            onTap: () => session._resetPicture(),
          ),
        ]),
      ],
      _SessionPanel.guide => [
        group([
          row(
            s.screenTouch,
            icon: Icons.touch_app_outlined,
            detail: s.touchControlsHelp,
          ),
          if (session._hostSupportsNativeTouch)
            row(
              s.nativeMultiTouch,
              icon: Icons.pan_tool_alt_outlined,
              detail: s.nativeTouchControlsHelp,
            ),
          row(
            s.mousePointer,
            icon: Icons.mouse_outlined,
            detail: s.pointerControlsHelp,
          ),
          row(s.keyboard, icon: Icons.keyboard_alt_outlined, detail: s.vkGuide),
        ]),
      ],
      _SessionPanel.windows => [
        group([
          if (session._remoteWindows.activeMobileStream case final active?)
            row(
              s.returnToFullscreenAction,
              icon: Icons.desktop_windows_outlined,
              text: active.appName,
              isAction: true,
              onTap: () {
                session._remoteWindows.returnToFullscreen();
                if (side) {
                  session._closeSidePanel();
                } else {
                  Navigator.pop(context);
                }
              },
            ),
          row(
            s.refreshWindows,
            icon: Icons.restart_alt_rounded,
            enabled: !session._remoteWindows.loading,
            isAction: true,
            onTap: () => session._remoteWindows.requestList(),
          ),
        ]),
        if (session._remoteWindows.loading && session._remoteWindows.windows.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.xl),
            child: Center(child: ORLoading()),
          )
        else if (session._remoteWindows.windows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: ORSpace.lg, horizontal: _inset),
            child: Text(
              s.noRemoteWindows,
              textAlign: TextAlign.center,
              style: t.body.copyWith(color: _Glass.secondary),
            ),
          )
        else
          group([
            for (final w in session._remoteWindows.windows)
              () {
                final iconBytes = session._remoteWindows.icons[w.iconKey];
                return row(
                  w.appName,
                  icon: iconBytes == null ? Icons.window_outlined : null,
                  leading: iconBytes != null
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: Image.memory(
                            iconBytes,
                            width: 24,
                            height: 24,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          ),
                        )
                      : null,
                  detail: w.title.isNotEmpty && w.title != w.appName
                      ? w.title
                      : '${w.width} × ${w.height}',
                  text: w.minimized ? s.windowMinimized : '${w.width}×${w.height}',
                  titleMaxLines: 1,
                  selected: session._remoteWindows.activeMobileStream?.windowId == w.windowId,
                  onTap: () {
                    session._remoteWindows.openWindow(w.windowId);
                    if (side) {
                      session._closeSidePanel();
                    } else {
                      Navigator.pop(context);
                    }
                  },
                );
              }(),
          ]),
      ],
      _SessionPanel.system => [
        group([
          row(
            s.lockDesktop,
            icon: Icons.lock_outline,
            enabled: session._canLockNow,
            onTap: session._lockDesktop,
          ),
          row(
            s.restartDevice,
            icon: Icons.restart_alt_rounded,
            enabled: controlsEnabled && session.widget.onRestart != null,
            onTap: session.widget.onRestart == null
                ? null
                : () => unawaited(session.widget.onRestart!(context)),
          ),
          row(
            s.shutdownDevice,
            icon: Icons.power_settings_new_rounded,
            enabled: controlsEnabled && session.widget.onShutdown != null,
            onTap: session.widget.onShutdown == null
                ? null
                : () => unawaited(session.widget.onShutdown!(context)),
          ),
        ]),
      ],
    };

    // On tablets the panel floats clear of the dock, so every corner is round.
    final tablet = MediaQuery.sizeOf(context).shortestSide >= 600;
    final radius = tablet
        ? BorderRadius.circular(28)
        : side
        ? const BorderRadius.horizontal(left: Radius.circular(ORRadius.xl))
        : const BorderRadius.vertical(top: Radius.circular(ORRadius.xl + 4));
    final nativeBlur = ORNativeBlurScope.isActive(context);
    final panelMaterial = Material(
      color: Color(
        side ? (nativeBlur ? 0x991E1E22 : 0xCC1E1E22) : 0xD8222226,
      ),
      shape: side
          ? RoundedRectangleBorder(
              borderRadius: radius,
              side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
            )
          : null,
      child: SizedBox(
        key: side ? const ValueKey("operations-side") : null,
        width: side
            ? (MediaQuery.sizeOf(context).width * 0.75).clamp(
                185.0,
                tablet ? 360.0 : 310.0,
              )
            : double.infinity,
        child: ConstrainedBox(
          constraints: side
              ? const BoxConstraints()
              : BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.72,
                ),
          child: SafeArea(
            top: side,
            bottom: side || !tablet,
            left: false,
            right: false,
            child: _SessionPanelTransition(
              panel: panel,
              visible: !side || session._sidePanel,
              resize: !side,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isControls && !side)
                    Container(
                      width: 36,
                      height: 5,
                      margin: const EdgeInsets.only(top: ORSpace.sm),
                      decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  if (!isControls) ...[
                    SizedBox(
                      height: 48,
                      child: Row(
                        children: [
                          ORIconButton(
                                  tooltip: s.back,
                                  onPressed: () => open(panel.parent),
                                  icon: Icons.arrow_back_rounded,
                                  size: 44,
                                  iconSize: 20,
                                ),
                                Expanded(
                                  child: Text(
                                    panel.title(s, mac: displays.mac),
                                    style: t.headline,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                ORIconButton(
                                  tooltip: s.close,
                                  onPressed: () => open(panel.parent),
                                  icon: Icons.close_rounded,
                                  size: 44,
                                  iconSize: 20,
                                ),
                              ],
                            ),
                          ),
                          const _GlassDivider(),
                        ],
                        Flexible(
                          child: ListView(
                            key: ValueKey('session-panel-${panel.name}'),
                            primary: false,
                            shrinkWrap: !side,
                            padding: EdgeInsets.fromLTRB(
                              isControls ? 0 : _inset,
                              isControls ? 0 : ORSpace.sm,
                              isControls ? 0 : _inset,
                              _inset,
                            ),
                            children: [
                              for (final child in body)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    bottom: ORSpace.sm,
                                  ),
                                  child: child,
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
    // Always keep Flutter's BackdropFilter so Flutter-drawn stage controls
    // (floating pointer buttons, scroll strip, virtual keys) beneath the panel
    // are frosted too, while transparent hole pixels pass through cleanly to
    // the SurfaceFlinger hardware blur layer over the video underlay.
    Widget panelCard = ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: panelMaterial,
      ),
    );
    if (nativeBlur) {
      panelCard = ORNativeBlurRegion(borderRadius: radius, child: panelCard);
    }
    return PopScope(
      canPop: side || panel == _SessionPanel.controls,
      onPopInvokedWithResult: (didPop, _) {
        if (!side && !didPop) open(panel.parent);
      },
      child: panelCard,
    );
  }
}

class _SessionPanelTransition extends StatefulWidget {
  const _SessionPanelTransition({
    required this.panel,
    required this.visible,
    required this.resize,
    required this.child,
  });

  final _SessionPanel panel;
  final bool visible;
  final bool resize;
  final Widget child;

  @override
  State<_SessionPanelTransition> createState() =>
      _SessionPanelTransitionState();
}

class _SessionPanelTransitionState extends State<_SessionPanelTransition>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: ORMotion.normal,
    value: 1,
  );
  (_SessionPanel, Widget)? _outgoing;
  bool _back = false;
  final _pageKeys = <_SessionPanel, GlobalKey>{};

  @override
  void didUpdateWidget(_SessionPanelTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.panel == widget.panel) return;
    if (!oldWidget.visible ||
        !widget.visible ||
        MediaQuery.disableAnimationsOf(context)) {
      _outgoing = null;
      _animation.value = 1;
      return;
    }
    _back = oldWidget.panel.parent == widget.panel;
    _outgoing = (oldWidget.panel, oldWidget.child);
    _animation.forward(from: 0);
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.resize || MediaQuery.disableAnimationsOf(context)) {
      return _pages();
    }
    return LayoutBuilder(
      builder: (context, limits) => ClipRect(
        child: AnimatedSize(
          duration: ORMotion.normal,
          curve: ORMotion.standard,
          alignment: Alignment.topCenter,
          child: _pages(outgoingMaxHeight: limits.maxHeight),
        ),
      ),
    );
  }

  Widget _pages({double? outgoingMaxHeight}) {
    return AnimatedBuilder(
      animation: _animation,
      child: widget.child,
      builder: (context, child) {
        final progress = ORMotion.standard.transform(_animation.value);
        final direction = _back ? -1.0 : 1.0;
        Widget page(
          _SessionPanel panel,
          Widget body,
          double x, {
          bool leaving = false,
        }) {
          return FractionalTranslation(
            key: _pageKeys.putIfAbsent(panel, GlobalKey.new),
            translation: Offset(x, 0),
            child: IgnorePointer(
              ignoring: leaving,
              child: ExcludeSemantics(excluding: leaving, child: body),
            ),
          );
        }

        Widget? leavingPage;
        if (_outgoing case (final panel, final body)
            when !_animation.isCompleted) {
          final leaving = page(
            panel,
            body,
            -direction * progress,
            leaving: true,
          );
          // Only the incoming page drives the bottom sheet's height.
          leavingPage = outgoingMaxHeight == null
              ? leaving
              : Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: outgoingMaxHeight),
                    child: leaving,
                  ),
                );
        }
        final pages = Stack(
          alignment: Alignment.topCenter,
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            ?leavingPage,
            page(widget.panel, child!, direction * (1 - progress)),
          ],
        );
        return outgoingMaxHeight == null ? ClipRect(child: pages) : pages;
      },
    );
  }
}
