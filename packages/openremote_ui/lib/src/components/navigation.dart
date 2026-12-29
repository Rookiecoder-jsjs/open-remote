// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;

import '../foundation/icons.dart';
import '../foundation/platform_profile.dart';
import '../foundation/theme.dart';
import '../foundation/tokens.dart';
import 'badges.dart';
import 'buttons.dart';
import 'glass_bar_button.dart';
import 'pressable.dart';
import 'surfaces.dart';

class ORSidebarItem {
  const ORSidebarItem({
    required this.id,
    required this.label,
    this.icon,
    this.leading,
    this.presence,
    this.muted = false,
    this.trailing,
  });

  final String id;
  final String label;
  final IconData? icon;

  /// Custom leading widget (e.g. [ORPlatformIcon]); wins over [icon].
  final Widget? leading;

  /// Shows a presence dot in the gutter when not null.
  final ORPresence? presence;
  final bool muted;

  /// Right-side badge, e.g. an active-connection count.
  final Widget? trailing;
}

class ORSidebarSection {
  const ORSidebarSection({
    required this.id,
    required this.title,
    required this.items,
    this.icon,
    this.collapsible = true,
  });

  final String id;
  final String title;
  final IconData? icon;
  final List<ORSidebarItem> items;
  final bool collapsible;
}

/// Grouped, collapsible sidebar (我的设备 / 远程协助 ...).
class ORSidebar extends StatefulWidget {
  const ORSidebar({
    super.key,
    required this.sections,
    required this.selectedId,
    required this.onSelect,
    this.header,
    this.footer,
    this.width = 248,
  });

  final List<ORSidebarSection> sections;
  final String? selectedId;
  final ValueChanged<String> onSelect;
  final Widget? header;
  final Widget? footer;
  final double width;

  @override
  State<ORSidebar> createState() => _OUSidebarState();
}

class _OUSidebarState extends State<ORSidebar> {
  final Set<String> _collapsed = {};

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final profile = context.or.platform;
    final flat = profile.sidebar == ORMaterialEffect.flat;
    return SizedBox(
      width: widget.width,
      child: ORGlass(
        effect: profile.sidebar,
        child: Container(
          color: flat ? c.sidebar : null,
          child: Column(children: [
            if (profile.titleBarInset > 0)
              ORWindowDragArea(child: SizedBox(height: profile.titleBarInset, width: double.infinity)),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: ORSpace.sm, vertical: ORSpace.sm),
                children: [
                  // Scrolls with the list (e.g. the "being controlled" card).
                  if (widget.header != null) widget.header!,
                  for (final s in widget.sections) ..._section(context, s),
                ],
              ),
            ),
            if (widget.footer != null) widget.footer!,
          ]),
        ),
      ),
    );
  }

  List<Widget> _section(BuildContext context, ORSidebarSection s) {
    final c = context.or.colors;
    final t = context.or.text;
    final collapsed = _collapsed.contains(s.id);
    return [
      ORPressable(
        onTap: s.collapsible
            ? () => setState(() => collapsed ? _collapsed.remove(s.id) : _collapsed.add(s.id))
            : null,
        semanticLabel: s.title,
        builder: (context, st) => Padding(
          padding: const EdgeInsets.fromLTRB(ORSpace.sm, ORSpace.md, ORSpace.sm, ORSpace.xs),
          child: Row(children: [
            if (s.icon != null) ...[
              Icon(s.icon, size: 17, color: c.textSecondary),
              const SizedBox(width: ORSpace.sm),
            ],
            Expanded(child: Text(s.title, style: t.bodyStrong.copyWith(color: c.textSecondary, fontSize: 13))),
            if (s.collapsible)
              AnimatedRotation(
                duration: ORMotion.normal,
                turns: collapsed ? 0.5 : 0,
                child: Icon(AppIcons.chevronUp, size: 18,
                    color: st.hovered ? c.textPrimary : c.textTertiary),
              ),
          ]),
        ),
      ),
      ClipRect(
        child: AnimatedSize(
          duration: ORMotion.normal,
          curve: ORMotion.standard,
          alignment: Alignment.topCenter,
          child: collapsed
              ? const SizedBox(width: double.infinity)
              : Column(children: [for (final i in s.items) _item(context, i)]),
        ),
      ),
    ];
  }

  Widget _item(BuildContext context, ORSidebarItem i) {
    final c = context.or.colors;
    final t = context.or.text;
    final m = context.or.metrics;
    final selected = i.id == widget.selectedId;
    return ORPressable(
      onTap: () => widget.onSelect(i.id),
      selected: selected,
      semanticLabel: i.label,
      builder: (context, s) => TweenAnimationBuilder<double>(
        tween: Tween(end: selected ? 2.0 : s.pressed ? 1.0 : s.hovered ? 0.5 : 0.0),
        duration: ORMotion.fast,
        builder: (context, k, child) {
          final Color bg;
          if (k > 1.0) {
            bg = Color.lerp(c.pressed, c.selected, k - 1.0)!;
          } else if (k > 0.5) {
            bg = Color.lerp(c.hover, c.pressed, (k - 0.5) * 2)!;
          } else {
            bg = Color.lerp(Colors.transparent, c.hover, k * 2)!;
          }
          return Container(
            height: m.sidebarRowHeight,
            margin: const EdgeInsets.symmetric(vertical: 1),
            padding: const EdgeInsets.only(right: ORSpace.sm),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(ORRadius.md - 2),
            ),
            child: child,
          );
        },
        child: Row(children: [
          SizedBox(
            width: 22,
            child: Center(
              child: i.presence == null ? null : ORPresenceDot(presence: i.presence!, size: 6),
            ),
          ),
          i.leading ??
              Icon(
                i.icon ?? AppIcons.circle,
                size: 18,
                color: selected ? c.accent : c.textSecondary,
              ),
          const SizedBox(width: ORSpace.md),
          Expanded(
            child: Text(
              i.label,
              overflow: TextOverflow.ellipsis,
              style: t.body.copyWith(
                color: i.muted ? c.textTertiary : c.textPrimary,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
          ?i.trailing,
        ]),
      ),
    );
  }
}

SystemUiOverlayStyle _barStyle(ORColors colors) =>
    (colors.brightness == Brightness.dark
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark).copyWith(
      statusBarColor: Colors.transparent,
      systemStatusBarContrastEnforced: false,
    );

/// The title stays in the route, above the scrollable part of a phone tab.
class ORHomePage extends StatelessWidget {
  const ORHomePage({super.key, required this.title, this.action, required this.child});

  const ORHomePage.profile({super.key, required this.child}) : title = null, action = null;

  final String? title;
  final Widget? action;
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: context.or.colors.background,
    child: Column(
      children: [
        if (title case final label?) ORHomeHeader(title: label, action: action),
        Expanded(
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: _barStyle(context.or.colors),
            child: SafeArea(top: title == null, bottom: false, child: child),
          ),
        ),
      ],
    ),
  );
}

class ORHomeHeader extends StatelessWidget {
  const ORHomeHeader({super.key, required this.title, this.action});

  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final m = context.or.metrics;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _barStyle(c),
      child: ColoredBox(
        color: c.background,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(m.pagePadding, ORHeaderSize.homeInset, m.pagePadding, 0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: ORHeaderSize.action),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: context.or.text.display.copyWith(fontSize: m.pageTitleSize, fontWeight: FontWeight.w500, height: 28 / 22),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (action != null) ...[
                    const SizedBox(width: ORSpace.sm),
                    SizedBox(height: ORHeaderSize.action, child: action),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A phone toolbar paints its own status area. Desktop keeps its window drag region.
class ORTopBar extends StatelessWidget implements PreferredSizeWidget {
  const ORTopBar({
    super.key,
    this.leading,
    this.leadingWidth,
    this.title,
    this.actions = const [],
    this.onBack,
    this.backTooltip = 'Back',
    this.useGlass = true,
    this.centerTitle,
  }) : _page = false, compact = false;

  /// A Scaffold app bar keeps route navigation even on wider screens.
  const ORTopBar.page({
    super.key,
    this.leading,
    this.leadingWidth,
    this.title,
    this.actions = const [],
    this.centerTitle,
    this.compact = false,
  }) : _page = true,
       useGlass = true,
       onBack = null,
       backTooltip = 'Back';

  final bool _page;

  final Widget? leading;
  final double? leadingWidth;
  final Widget? title;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final String backTooltip;
  final bool useGlass;
  final bool? centerTitle;
  final bool compact;

  @override
  Size get preferredSize => Size.fromHeight(compact ? ORHeaderSize.compact : ORHeaderSize.toolbar);

  // Keep standalone actions in regular page headers consistent, including
  // text actions that collapse to an icon at large Dynamic Type sizes.
  static Widget _barAction(Widget action) => switch (action) {
    ORButton button => ORGlassBarButton.action(button),
    ORIconButton button when button.icon == AppIcons.add =>
      ORGlassBarButton.icon('plus', button),
    ORIconButton button when button.icon == AppIcons.refresh =>
      ORGlassBarButton.icon('arrow.clockwise', button),
    _ => action,
  };

  @override
  Widget build(BuildContext context) {
    final m = context.or.metrics;
    final c = context.or.colors;
    final glass = useGlass && ORGlassBarScope.enabled(context);
    final back = onBack == null
        ? null
        : m.isMobileLayout
            ? IconButton(
                icon: const Icon(AppIcons.backIos, size: 20),
                tooltip: backTooltip,
                onPressed: onBack,
              )
            : ORIconButtonLite(icon: AppIcons.backIos, tooltip: backTooltip, onTap: onBack);
    final backButton = back != null && glass
        ? ORGlassBarButton(
            label: backTooltip,
            symbol: 'chevron.backward',
            onPressed: onBack,
            fallback: back,
          )
        : back;
    final end = glass ? actions.map(_barAction).toList() : actions;
    if (_page || m.isMobileLayout) {
      final resolvedLeading =
          leading ?? backButton ?? (glass ? ORGlassBarButton.leading(context) : null);
      final resolvedLeadingWidth =
          leadingWidth ?? (glass ? ORGlassBarButton.leadingWidth(context) : m.isMobileLayout ? 40 : null);
      final resolvedCenter = centerTitle ?? m.isMobileLayout;
      final titleStyle = m.isMobileLayout
          ? context.or.text.title.copyWith(fontSize: 17, height: 22 / 17, fontWeight: FontWeight.w400)
          : context.or.text.title;
      final actionsPadding = EdgeInsetsDirectional.only(end: m.pagePadding);
      if (glass) {
        // On iOS 26 Impeller, painting Flutter content after a UiKitView during a
        // route transition over another route's UiKitViews lets the earlier
        // overlay slice occlude the trailing Flutter content. Keep the pure-Flutter
        // title painted before leading/actions glass buttons while preserving
        // NavigationToolbar's exact layout.
        final styledTitle = title == null
            ? null
            : Semantics(
                header: true,
                child: DefaultTextStyle(
                  style: titleStyle.copyWith(color: titleStyle.color ?? c.textPrimary),
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  child: MediaQuery.withClampedTextScaling(
                    maxScaleFactor: 1.34,
                    child: title!,
                  ),
                ),
              );
        final styledLeading = resolvedLeading == null
            ? null
            : ConstrainedBox(
                constraints: BoxConstraints.tightFor(width: resolvedLeadingWidth ?? kToolbarHeight),
                child: resolvedLeading,
              );
        final styledTrailing = end.isEmpty
            ? null
            : Padding(
                padding: ORGlassBarButton.actionsPadding(context) ?? actionsPadding,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: end,
                ),
              );
        return AppBar(
          automaticallyImplyLeading: false,
          toolbarHeight: preferredSize.height,
          backgroundColor: c.background,
          foregroundColor: c.textPrimary,
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
          elevation: 0,
          systemOverlayStyle: _barStyle(c),
          flexibleSpace: SafeArea(
            bottom: false,
            child: SizedBox(
              height: preferredSize.height,
              child: IconTheme.merge(
                data: IconThemeData(color: c.textPrimary),
                child: _GlassToolbar(
                  leading: styledLeading,
                  middle: styledTitle,
                  trailing: styledTrailing,
                  centerMiddle: resolvedCenter,
                ),
              ),
            ),
          ),
        );
      }
      return AppBar(
        toolbarHeight: preferredSize.height,
        backgroundColor: c.background,
        foregroundColor: c.textPrimary,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        systemOverlayStyle: _barStyle(c),
        leadingWidth: resolvedLeadingWidth,
        leading: resolvedLeading,
        centerTitle: resolvedCenter,
        titleSpacing: 0,
        titleTextStyle: titleStyle,
        title: title,
        actionsPadding: actionsPadding,
        actions: end,
      );
    }
    final pad = m.pagePadding - ORSpace.sm;
    return ORWindowDragArea(child: Container(
      height: 52,
      padding: EdgeInsets.symmetric(horizontal: pad),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.divider))),
      child: Row(children: [
        ?backButton,
        if (leading != null) ...[leading!, const SizedBox(width: ORSpace.md)],
        if (title != null)
          Expanded(child: DefaultTextStyle.merge(style: context.or.text.title, child: title!))
        else
          const Spacer(),
        ...end,
      ]),
    ));
  }
}

enum _GlassToolbarSlot { leading, middle, trailing }

/// Same geometry as [NavigationToolbar] (`middleSpacing: 0`), but paints
/// [middle] before [leading] and [trailing] so pure-Flutter titles are never
/// split behind iOS platform-view overlays during route transitions.
class _GlassToolbar extends StatelessWidget {
  const _GlassToolbar({
    this.leading,
    this.middle,
    this.trailing,
    required this.centerMiddle,
  });

  final Widget? leading;
  final Widget? middle;
  final Widget? trailing;
  final bool centerMiddle;

  @override
  Widget build(BuildContext context) => CustomMultiChildLayout(
    delegate: _GlassToolbarLayout(
      centerMiddle: centerMiddle,
      textDirection: Directionality.of(context),
    ),
    children: [
      if (middle != null) LayoutId(id: _GlassToolbarSlot.middle, child: middle!),
      if (leading != null) LayoutId(id: _GlassToolbarSlot.leading, child: leading!),
      if (trailing != null) LayoutId(id: _GlassToolbarSlot.trailing, child: trailing!),
    ],
  );
}

class _GlassToolbarLayout extends MultiChildLayoutDelegate {
  _GlassToolbarLayout({required this.centerMiddle, required this.textDirection});

  final bool centerMiddle;
  final TextDirection textDirection;

  @override
  void performLayout(Size size) {
    var leadingWidth = 0.0;
    var trailingWidth = 0.0;

    if (hasChild(_GlassToolbarSlot.leading)) {
      final constraints = BoxConstraints(
        maxWidth: size.width,
        minHeight: size.height,
        maxHeight: size.height,
      );
      leadingWidth = layoutChild(_GlassToolbarSlot.leading, constraints).width;
      final leadingX = switch (textDirection) {
        TextDirection.rtl => size.width - leadingWidth,
        TextDirection.ltr => 0.0,
      };
      positionChild(_GlassToolbarSlot.leading, Offset(leadingX, 0.0));
    }

    if (hasChild(_GlassToolbarSlot.trailing)) {
      final trailingSize = layoutChild(_GlassToolbarSlot.trailing, BoxConstraints.loose(size));
      final trailingX = switch (textDirection) {
        TextDirection.rtl => 0.0,
        TextDirection.ltr => size.width - trailingSize.width,
      };
      final trailingY = (size.height - trailingSize.height) / 2.0;
      trailingWidth = trailingSize.width;
      positionChild(_GlassToolbarSlot.trailing, Offset(trailingX, trailingY));
    }

    if (hasChild(_GlassToolbarSlot.middle)) {
      final maxWidth = math.max(size.width - leadingWidth - trailingWidth, 0.0);
      final middleSize = layoutChild(
        _GlassToolbarSlot.middle,
        BoxConstraints.loose(size).copyWith(maxWidth: maxWidth),
      );
      var middleStart = leadingWidth;
      final middleY = (size.height - middleSize.height) / 2.0;
      if (centerMiddle) {
        middleStart = (size.width - middleSize.width) / 2.0;
        if (middleStart + middleSize.width > size.width - trailingWidth) {
          middleStart = size.width - trailingWidth - middleSize.width;
        } else if (middleStart < leadingWidth) {
          middleStart = leadingWidth;
        }
      }
      final middleX = switch (textDirection) {
        TextDirection.rtl => size.width - middleSize.width - middleStart,
        TextDirection.ltr => middleStart,
      };
      positionChild(_GlassToolbarSlot.middle, Offset(middleX, middleY));
    }
  }

  @override
  bool shouldRelayout(_GlassToolbarLayout oldDelegate) =>
      oldDelegate.centerMiddle != centerMiddle || oldDelegate.textDirection != textDirection;
}

/// Per-view overrides. Sharing an engine must not redirect the main window's
/// drag and caption callbacks to the last attached view.
class ORWindowActions extends InheritedWidget {
  const ORWindowActions({super.key, required super.child, required this.drag,
    required this.toggle, required this.minimize, required this.close, required this.maximized});
  final VoidCallback drag, toggle, minimize, close;
  final ValueListenable<bool> maximized;
  static ORWindowActions? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ORWindowActions>();
  @override
  bool updateShouldNotify(ORWindowActions oldWidget) => true;
}

/// Lets the user move the window by dragging empty chrome, when the app has
/// set [ORWindowChrome.startDrag] (transparent macOS title bar). Buttons
/// inside still receive taps.
class ORWindowDragArea extends StatefulWidget {
  const ORWindowDragArea({super.key, required this.child, this.header = false});
  final bool header;
  final Widget child;

  @override
  State<ORWindowDragArea> createState() => _OUWindowDragAreaState();
}

class _OUWindowDragAreaState extends State<ORWindowDragArea> {
  Duration? _lastDown;
  Offset? _lastPos;

  // A press on a button (it shows the click cursor) is not title bar.
  bool _onControl(PointerDownEvent e) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, e.position, View.of(context).viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMouseRegion && target.cursor == SystemMouseCursors.click) return true;
    }
    return false;
  }

  // Double-click detection without a DoubleTapGestureRecognizer, which
  // would delay every single tap on the buttons inside.
  void _down(PointerDownEvent e) {
    final toggle = ORWindowActions.of(context)?.toggle ?? ORWindowChrome.toggleMaximize;
    if (toggle == null || e.buttons != kPrimaryButton) return;
    final last = _lastDown, pos = _lastPos;
    if (last != null &&
        pos != null &&
        e.timeStamp - last < kDoubleTapTimeout &&
        (e.position - pos).distance < kDoubleTapSlop &&
        !_onControl(e)) {
      _lastDown = null;
      toggle();
      return;
    }
    _lastDown = e.timeStamp;
    _lastPos = e.position;
  }

  @override
  Widget build(BuildContext context) {
    final local = ORWindowActions.of(context);
    final drag = local?.drag ?? ORWindowChrome.startDrag;
    // Narrow desktop windows (About, Message Center) use phone metrics
    // but still have a native window with a custom title bar.
    if (drag == null || (local == null && !ORWindowChrome.customTitleBar)) return widget.child;
    final layout = ORWindowChrome.linuxButtons;
    final bar = Listener(
      onPointerDown: _down,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanStart: (_) => drag(),
        child: widget.child,
      ),
    );
    if (!widget.header || layout == null) return bar;
    return ValueListenableBuilder<String>(
      valueListenable: layout,
      builder: (context, value, child) {
        final (left, right) = linuxButtonGroups(value);
        return ColoredBox(
          color: context.or.colors.surface,
          child: Row(children: [
            if (left.isNotEmpty) _LinuxButtons(left),
            Expanded(child: child!),
            if (right.isNotEmpty) _LinuxButtons(right),
          ]),
        );
      },
      child: bar,
    );
  }
}

/// GNOME allows either side to be empty and also lists non-window controls.
(List<String>, List<String>) linuxButtonGroups(String value) {
  final parts = value.split(':');
  final available = {'minimize', 'maximize', 'close'};
  List<String> parse(String side) => side.split(',').map((v) => v.trim()).where(available.remove).toList();
  if (parts.length != 2) return ([], available.toList());
  return (parse(parts.first), parse(parts.last));
}

class _LinuxButtons extends StatelessWidget {
  const _LinuxButtons(this.actions);
  final List<String> actions;
  @override
  Widget build(BuildContext context) {
    final local = ORWindowActions.of(context);
    final c = context.or.colors;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: ValueListenableBuilder<bool>(
        valueListenable: local?.maximized ?? ORWindowChrome.maximized!,
        builder: (context, maximized, _) => Row(mainAxisSize: MainAxisSize.min, children: [
          for (final action in actions)
            Builder(builder: (_) {
              final (icon, label, callback) = switch (action) {
                'minimize' => (AppIcons.windowMinimize, zh ? '最小化' : 'Minimize', local?.minimize ?? ORWindowChrome.minimize),
                'maximize' => maximized
                    ? (AppIcons.windowRestore, zh ? '还原' : 'Restore', local?.toggle ?? ORWindowChrome.toggleMaximize)
                    : (AppIcons.windowMaximize, zh ? '最大化' : 'Maximize', local?.toggle ?? ORWindowChrome.toggleMaximize),
                _ => (AppIcons.close, zh ? '关闭' : 'Close', local?.close ?? ORWindowChrome.close),
              };
              return Tooltip(
                message: label,
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: callback,
                    child: Container(
                      margin: const EdgeInsets.all(5),
                      width: 24, height: 24,
                      decoration: BoxDecoration(shape: BoxShape.circle, color: c.textPrimary.withValues(alpha: .095)),
                      child: Icon(icon, size: 15, color: c.textPrimary),
                    ),
                  ),
                ),
              );
            }),
        ]),
      ),
    );
  }
}

/// Minimize and close buttons sized to match the Windows toolbar icons.
class ORWindowCaptionButtons extends StatelessWidget {
  const ORWindowCaptionButtons({
    super.key,
    this.size = 36,
    this.minimize = true,
    this.maximize = false,
  });
  final double size;

  /// Shows the minimize button (omit for fixed close-only utility windows).
  final bool minimize;

  /// Adds maximize / restore between minimize and close (session windows).
  final bool maximize;

  @override
  Widget build(BuildContext context) {
    final local = ORWindowActions.of(context);
    if (ORWindowChrome.linuxButtons != null) return const SizedBox.shrink();
    final maximized = local?.maximized ?? ORWindowChrome.maximized;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (minimize) ...[
        _CaptionButton(icon: AppIcons.windowMinimize, size: size, onTap: local?.minimize ?? ORWindowChrome.minimize),
        const SizedBox(width: ORSpace.xs),
      ],
      if (maximize) ...[
        ValueListenableBuilder<bool>(
          valueListenable: maximized ?? ValueNotifier(false),
          builder: (context, on, _) => _CaptionButton(
            icon: on ? AppIcons.windowRestore : AppIcons.windowMaximize,
            iconSize: on ? 15 : 17,
            size: size,
            onTap: local?.toggle ?? ORWindowChrome.toggleMaximize,
          ),
        ),
        const SizedBox(width: ORSpace.xs),
      ],
      _CaptionButton(icon: AppIcons.close, size: size, danger: true, onTap: local?.close ?? ORWindowChrome.close),
    ]);
  }
}

class _CaptionButton extends StatefulWidget {
  const _CaptionButton({required this.icon, required this.size, this.onTap, this.danger = false, this.iconSize = 20});
  final IconData icon;
  final double iconSize;
  final double size;
  final VoidCallback? onTap;
  final bool danger;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hover = false;
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    // Basic cursor on purpose: system caption buttons show no hand.
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _down = true),
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onTap,
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: !_hover ? 0.0 : _down ? 1.0 : 0.5),
          duration: ORMotion.fast,
          builder: (context, k, child) {
            final hoverBg = widget.danger ? const Color(0xFFC42B1C) : c.hover;
            final downBg = widget.danger ? const Color(0xFFB0281A) : c.pressed;
            final bg = k <= 0.5
                ? Color.lerp(Colors.transparent, hoverBg, k * 2)
                : Color.lerp(hoverBg, downBg, (k - 0.5) * 2);
            return Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(ORRadius.sm)),
              alignment: Alignment.center,
              child: child,
            );
          },
          child: Icon(widget.icon, size: widget.iconSize, color: _hover && widget.danger ? Colors.white : c.textSecondary),
        ),
      ),
    );
  }
}

/// Full-width title bar for immersive mode on Windows. Drag to move,
/// double-click to maximize, or drag the top 4 px to resize.
class ORWindowTitleBar extends StatelessWidget {
  const ORWindowTitleBar({super.key, this.title, this.actions = const [], this.height = 48});
  final Widget? title;
  final List<Widget> actions;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final resize = ORWindowChrome.startResizeTop;
    return Stack(children: [
      ORWindowDragArea(
        header: true,
        child: Container(
          height: height,
          padding: const EdgeInsets.only(left: ORSpace.lg, right: ORSpace.sm),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.divider))),
          child: Row(children: [
            ?title,
            const Spacer(),
            ...actions,
            Container(
              width: 1,
              height: 18,
              margin: const EdgeInsets.symmetric(horizontal: ORSpace.sm),
              color: c.divider,
            ),
            const ORWindowCaptionButtons(),
          ]),
        ),
      ),
      if (resize != null)
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 4,
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeUpDown,
            child: GestureDetector(behavior: HitTestBehavior.opaque, onPanStart: (_) => resize()),
          ),
        ),
    ]);
  }
}

/// Minimal icon button without the toolbar sizing of ORIconButton; kept
/// here to avoid a dependency cycle with buttons.dart.
class ORIconButtonLite extends StatelessWidget {
  const ORIconButtonLite({super.key, required this.icon, required this.tooltip, this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    return Tooltip(
      message: tooltip,
      child: ORPressable(
        onTap: onTap,
        semanticLabel: tooltip,
        builder: (context, s) => Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: s.hovered ? c.hover : Colors.transparent,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 20, color: c.textPrimary),
        ),
      ),
    );
  }
}

class ORTabItem {
  const ORTabItem({required this.icon, required this.label, IconData? selectedIcon})
      : selectedIcon = selectedIcon ?? icon;
  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

/// Material navigation on Android and the floating fallback for iOS and web.
class ORTabBar extends StatelessWidget {
  const ORTabBar({super.key, required this.items, required this.index, required this.onChanged});

  final List<ORTabItem> items;
  final int index;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    if (context.or.platform.host == ORHost.android) {
      // Keep Material's hit targets, keyboard navigation and tab semantics.
      // The filled icon and label carry selection without a second capsule.
      final bar = NavigationBar(
        height: 59,
        maintainBottomViewPadding: true,
        backgroundColor: c.surface,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        indicatorColor: Colors.transparent,
        selectedIndex: index,
        onDestinationSelected: onChanged,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        labelPadding: const EdgeInsets.only(top: 1, bottom: 11),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return t.label.copyWith(
            fontSize: 10,
            height: 1.2,
            color: selected ? c.accent : c.textSecondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          );
        }),
        destinations: [
          for (final item in items)
            NavigationDestination(
              icon: Icon(item.icon, size: 22, color: c.textSecondary),
              selectedIcon: Icon(item.selectedIcon, size: 22, color: c.accent),
              label: item.label,
            ),
        ],
      );
      if (MediaQuery.sizeOf(context).width < 600) return bar;
      return DecoratedBox(
        decoration: BoxDecoration(
          color: c.surface,
          border: Border(top: BorderSide(color: c.divider, width: .5)),
        ),
        child: Center(heightFactor: 1, child: SizedBox(width: 520, child: bar)),
      );
    }
    final bottom = MediaQuery.paddingOf(context).bottom;
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final inset = wide ? ((MediaQuery.sizeOf(context).width - 420) / 2) : ORSpace.lg;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        inset,
        0,
        inset,
        bottom > 0
            ? bottom
            : wide
            ? 16
            : ORSpace.md,
      ),
      child: ORGlass(
        elevated: true,
        borderRadius: BorderRadius.circular(ORRadius.pill),
        padding: const EdgeInsets.all(ORSpace.xs + 1),
        child: Row(
          children: [
            for (var i = 0; i < items.length; i++)
              Expanded(
                child: ORPressable(
                  onTap: () => onChanged(i),
                  selected: i == index,
                  semanticLabel: items[i].label,
                  builder: (context, s) => TweenAnimationBuilder<double>(
                    tween: Tween(end: i == index ? 1.0 : 0.0),
                    duration: ORMotion.normal,
                    curve: ORMotion.standard,
                    builder: (context, k, child) => Container(
                      height: 54,
                      decoration: BoxDecoration(
                        color: Color.lerp(Colors.transparent, c.accentSoft, k),
                        borderRadius: BorderRadius.circular(ORRadius.pill),
                      ),
                      child: child,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          i == index ? items[i].selectedIcon : items[i].icon,
                          size: 22,
                          color: i == index ? c.accent : c.textSecondary,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          items[i].label,
                          style: t.caption.copyWith(
                            fontSize: 11,
                            color: i == index ? c.accent : c.textSecondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Native desktop keeps the sidebar. Mobile and narrow web use a tab bar.
class ORAdaptiveScaffold extends StatelessWidget {
  const ORAdaptiveScaffold({
    super.key,
    required this.sidebar,
    required this.tabs,
    required this.tabIndex,
    required this.onTabChanged,
    required this.body,
    this.tabBar,
    this.resizeToAvoidBottomInset = true,
    this.windowTitle,
    this.windowActions = const [],
    this.cover,
  });

  /// Desktop: replaces the sidebar and body (below the title bar), e.g. the
  /// expanded "being controlled" panel. Ignored on phones.
  final Widget? cover;

  /// Windows immersive title bar ([ORWindowChrome.captionButtons]): left
  /// side (app mark and name) and app-wide actions before the caption
  /// buttons.
  final Widget? windowTitle;
  final List<Widget> windowActions;

  final Widget sidebar;
  final List<ORTabItem> tabs;
  final int tabIndex;
  final ValueChanged<int> onTabChanged;
  final Widget body;

  /// Replaces the platform-specific [ORTabBar] on phones, e.g. with the system tab
  /// bar on iOS 26 (`ORNativeTabBar` from `openremote_native`).
  final Widget? tabBar;
  final bool resizeToAvoidBottomInset;

  @override
  Widget build(BuildContext context) {
    final m = context.or.metrics;
    final c = context.or.colors;
    final contentSurface = context.or.contentSurface;
    if (m.isMobileLayout) {
      // The whole home route, including its bottom bar and system inset,
      // participates in the platform page transition.
      return Scaffold(
        backgroundColor: c.background,
        resizeToAvoidBottomInset: resizeToAvoidBottomInset,
        body: body,
        bottomNavigationBar: tabBar ??
            ORTabBar(items: tabs, index: tabIndex, onChanged: onTabChanged),
      );
    }
    final inset = context.or.platform.titleBarInset;
    // The cover grows out of the top-left corner (where the sidebar card
    // sits) and shrinks back into it; the pages stay mounted underneath.
    final Widget columns = Stack(children: [
      Positioned.fill(
        child: Row(children: [
          sidebar,
          Container(width: 1, color: c.divider),
          Expanded(child: ColoredBox(color: contentSurface, child: body)),
        ]),
      ),
      Positioned.fill(
        child: AnimatedSwitcher(
          duration: ORMotion.slow,
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween(begin: 0.25, end: 1.0).animate(animation),
              alignment: Alignment.topLeft,
              child: child,
            ),
          ),
          child: cover == null
              ? const SizedBox.shrink(key: ValueKey('no-cover'))
              : ColoredBox(
                  key: const ValueKey('cover'),
                  color: c.surface,
                  child: Column(children: [
                    if (inset > 0 && !ORWindowChrome.captionButtons)
                      ORWindowDragArea(child: SizedBox(height: inset, width: double.infinity)),
                    Expanded(child: cover!),
                  ]),
                ),
        ),
      ),
    ]);
    return ColoredBox(
      // With a native backdrop the sidebar column must stay clear.
      color: context.or.platform.nativeBackdrop ? Colors.transparent : c.surface,
      child: ORWindowChrome.captionButtons
          ? Column(children: [
              ORWindowTitleBar(title: windowTitle, actions: windowActions),
              Expanded(child: columns),
            ])
          : columns,
    );
  }
}
