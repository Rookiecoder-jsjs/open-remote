// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../foundation/icons.dart';
import '../foundation/platform_profile.dart';
import '../foundation/theme.dart';
import '../foundation/tokens.dart';
import 'controls.dart';
import 'display.dart';
import 'native_blur.dart';
import 'overlays.dart';
import 'pressable.dart';
import 'surfaces.dart';

/// Menu model. The same tree drives the Flutter menu here and, on macOS, can
/// be handed to a native NSMenu so the control centre gets the system look.
sealed class ORMenuEntry {
  const ORMenuEntry();
}

class ORMenuItem extends ORMenuEntry {
  const ORMenuItem({
    required this.label,
    this.icon,
    this.shortcut,
    this.checked = false,
    this.destructive = false,
    this.enabled = true,
    this.detail,
    this.badge,
    this.onTap,
    this.children,
  });

  final String label;
  final IconData? icon;
  final String? shortcut;
  final bool checked;
  final bool destructive;
  final bool enabled;

  /// Explanatory text under the label (may wrap to several lines).
  final String? detail;

  /// Small trailing badge, e.g. "NEW".
  final String? badge;
  final VoidCallback? onTap;
  final List<ORMenuEntry>? children;

  bool get hasSubmenu => children != null && children!.isNotEmpty;
}

/// Non-interactive group title inside a menu ("键盘", "鼠标").
class ORMenuHeader extends ORMenuEntry {
  const ORMenuHeader(this.label);
  final String label;
}

class ORMenuDivider extends ORMenuEntry {
  const ORMenuDivider();
}

/// Inline slider entry inside a menu panel (e.g. the 声音 volume bar).
/// When a submenu contains only a single [ORMenuSlider], [ORMenuPanel]
/// renders it as a compact frosted-glass capsule aligned with its parent row.
class ORMenuSlider extends ORMenuEntry {
  const ORMenuSlider({
    required this.label,
    required this.value,
    this.min = 0,
    this.max = 100,
    this.icon,
    this.mutedIcon,
    this.muted = false,
    this.enabled = true,
    this.onChanged,
    this.onChangeEnd,
    this.onToggleMute,
  }) : assert(max > min);

  final String label;
  final double value;
  final double min;
  final double max;
  final IconData? icon;
  final IconData? mutedIcon;
  final bool muted;
  final bool enabled;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final VoidCallback? onToggleMute;
}

bool _isSingleSlider(List<ORMenuEntry> entries) => entries.length == 1 && entries.first is ORMenuSlider;

/// Inner padding of a menu panel; rows align to it.
const double _kPanelPad = 5;
const double _kRowMargin = 1;
const double _kSliderCapsuleHeight = 44;

/// A single menu panel, sized like a native menu.
///
/// Exactly one row is highlighted at a time: the hovered row, or — when the
/// pointer is elsewhere — the row whose submenu is open ([openIndex]).
class ORMenuPanel extends StatefulWidget {
  const ORMenuPanel({
    super.key,
    required this.entries,
    this.width = 240,
    this.openIndex,
    this.onItem,
    this.onHoverItem,
    this.rowKeys,
    this.scrollable = false,
    this.leadingEntry,
  });

  final List<ORMenuEntry> entries;
  final double width;

  /// Index of the item whose submenu is open.
  final int? openIndex;

  /// Called on tap/activation of an enabled item, after [ORMenuItem.onTap].
  final void Function(int index, ORMenuItem item)? onItem;

  /// Called when the pointer enters an enabled item (used to open submenus
  /// on hover, as native menus do).
  final void Function(int index, ORMenuItem item)? onHoverItem;

  /// Optional keys so a parent can measure row positions.
  final Map<int, GlobalKey>? rowKeys;
  final bool scrollable;

  /// An action pinned above the menu's scrollable rows.
  final ORMenuItem? leadingEntry;

  @override
  State<ORMenuPanel> createState() => _OUMenuPanelState();
}

class _OUMenuPanelState extends State<ORMenuPanel> {
  int? _hovered;

  @override
  Widget build(BuildContext context) {
    final inPopover = ORPopoverScope.maybeOf(context) != null;
    final flatPopover = inPopover && !ORNativeBlurScope.isActive(context);
    final leading = widget.leadingEntry;
    if (leading == null && _isSingleSlider(widget.entries)) {
      final radius = BorderRadius.circular(ORRadius.lg + 2);
      final panel = SizedBox(
        width: widget.width,
        child: ORGlass(
          elevated: true,
          effect: flatPopover ? ORMaterialEffect.flat : null,
          tintOpacity: flatPopover ? 0.86 : null,
          borderRadius: radius,
          padding: const EdgeInsets.symmetric(horizontal: ORSpace.md + 2, vertical: ORSpace.sm - 1),
          child: _MenuSliderRow(entry: widget.entries.first as ORMenuSlider),
        ),
      );
      return wrapPopoverOpticalSurface(context, borderRadius: radius, child: panel);
    }
    final active = _hovered ?? widget.openIndex;
    final reserveCheck = widget.entries.any((e) => e is ORMenuItem && e.checked);
    final t = context.or.text;
    final c = context.or.colors;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < widget.entries.length; i++)
          switch (widget.entries[i]) {
            ORMenuDivider() => const Padding(
                padding: EdgeInsets.symmetric(vertical: ORSpace.xs, horizontal: ORSpace.sm + 2),
                child: ORDivider(),
              ),
            ORMenuHeader(:final label) => Padding(
                padding: const EdgeInsets.fromLTRB(ORSpace.sm + 2, ORSpace.sm, ORSpace.sm, 2),
                child: Text(label, style: t.bodyStrong.copyWith(color: c.textPrimary)),
              ),
            final ORMenuSlider slider => Padding(
                padding: const EdgeInsets.symmetric(horizontal: ORSpace.sm, vertical: ORSpace.xs),
                child: _MenuSliderRow(entry: slider),
              ),
            final ORMenuItem item => _MenuRow(
                key: widget.rowKeys?[i],
                item: item,
                active: active == i,
                reserveCheck: reserveCheck,
                onEnter: item.enabled
                    ? () {
                        setState(() => _hovered = i);
                        widget.onHoverItem?.call(i, item);
                      }
                    : null,
                onTap: item.enabled
                    ? () {
                        item.onTap?.call();
                        widget.onItem?.call(i, item);
                      }
                    : null,
              ),
          },
      ],
    );
    final rows = widget.scrollable
        ? SingleChildScrollView(primary: false, child: content)
        : content;
    final radius = BorderRadius.circular(ORRadius.md);
    final panel = SizedBox(
      width: widget.width,
      child: ORGlass(
        elevated: true,
        effect: flatPopover ? ORMaterialEffect.flat : null,
        tintOpacity: flatPopover ? 0.86 : null,
        borderRadius: radius,
        padding: const EdgeInsets.all(_kPanelPad),
        child: MouseRegion(
          onExit: (_) => setState(() => _hovered = null),
          child: leading == null
              ? rows
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _MenuRow(
                      item: leading,
                      active: active == -1,
                      reserveCheck: reserveCheck,
                      onEnter: () => setState(() => _hovered = -1),
                      onTap: leading.onTap,
                    ),
                    Flexible(child: rows),
                  ],
                ),
        ),
      ),
    );
    return wrapPopoverOpticalSurface(context, borderRadius: radius, child: panel);
  }
}

class _MenuSliderRow extends StatefulWidget {
  const _MenuSliderRow({required this.entry});
  final ORMenuSlider entry;

  @override
  State<_MenuSliderRow> createState() => _MenuSliderRowState();
}

class _MenuSliderRowState extends State<_MenuSliderRow> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final c = context.or.colors;
    final t = context.or.text;
    final shown = (_dragging ?? entry.value).clamp(entry.min, entry.max);
    final muted = _dragging != null ? shown <= entry.min : (entry.muted || shown <= entry.min);
    final iconData = muted ? (entry.mutedIcon ?? entry.icon) : entry.icon;
    final fg = entry.enabled ? c.textPrimary : c.textSecondary.withValues(alpha: 0.62);
    final iconActive = entry.enabled || entry.onToggleMute != null;
    final iconColor = !iconActive
        ? c.textSecondary.withValues(alpha: 0.62)
        : muted
            ? c.textSecondary
            : c.textPrimary;

    Widget? iconWidget;
    if (iconData != null) {
      final glyph = Icon(iconData, size: 18, color: iconColor);
      iconWidget = entry.onToggleMute == null
          ? glyph
          : ORPressable(
              onTap: entry.onToggleMute,
              semanticLabel: entry.label,
              builder: (context, s) => TweenAnimationBuilder<double>(
                tween: Tween(end: s.pressed ? 1.0 : s.hovered ? 0.5 : 0.0),
                duration: ORMotion.fast,
                builder: (context, k, child) => Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: k <= 0.5
                        ? Color.lerp(Colors.transparent, c.hover, k * 2)
                        : Color.lerp(c.hover, c.pressed, (k - 0.5) * 2),
                    borderRadius: BorderRadius.circular(ORRadius.sm),
                  ),
                  child: child,
                ),
                child: glyph,
              ),
            );
    }

    return Row(children: [
      if (iconWidget != null) ...[
        iconWidget,
        const SizedBox(width: 6),
      ],
      Text(entry.label, style: t.body.copyWith(color: fg)),
      const SizedBox(width: ORSpace.md),
      Expanded(
        child: ORSlider(
          value: shown,
          min: entry.min,
          max: entry.max,
          semanticLabel: entry.label,
          onChanged: entry.enabled && (entry.onChanged != null || entry.onChangeEnd != null)
              ? (v) {
                  setState(() => _dragging = v);
                  entry.onChanged?.call(v);
                }
              : null,
          onChangeEnd: entry.enabled
              ? (v) {
                  setState(() => _dragging = null);
                  entry.onChangeEnd?.call(v);
                }
              : null,
        ),
      ),
    ]);
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    super.key,
    required this.item,
    required this.active,
    required this.reserveCheck,
    this.onTap,
    this.onEnter,
  });

  final ORMenuItem item;
  final bool active;
  final bool reserveCheck;
  final VoidCallback? onTap;
  final VoidCallback? onEnter;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    final enabled = onTap != null;
    // The menu is translucent glass, so over a dark remote picture the light
    // theme's tertiary grey nearly vanished. Values and disabled rows use the
    // secondary tone, which keeps contrast on both plain and darkened glass.
    final fg = !enabled
        ? c.textSecondary.withValues(alpha: 0.62)
        : active
            ? c.onAccent
            : item.destructive
                ? c.danger
                : c.textPrimary;
    final dim = active ? c.onAccent.withValues(alpha: 0.78) : c.textSecondary;
    return MouseRegion(
      onEnter: onEnter == null ? null : (_) => onEnter!(),
      child: ORPressable(
        onTap: onTap,
        semanticLabel: item.label,
        selected: item.checked,
        builder: (context, s) => Container(
          margin: const EdgeInsets.symmetric(vertical: _kRowMargin),
          padding: const EdgeInsets.symmetric(horizontal: ORSpace.sm, vertical: 5),
          decoration: BoxDecoration(
            color: active ? (item.destructive ? c.danger : c.accent) : Colors.transparent,
            borderRadius: BorderRadius.circular(ORRadius.sm),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (reserveCheck)
              SizedBox(
                width: 20,
                child: item.checked
                    ? Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(AppIcons.check, size: 16, color: fg),
                      )
                    : null,
              ),
            if (item.icon != null) ...[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(item.icon, size: 17, color: item.destructive && !active ? c.danger : fg),
              ),
              const SizedBox(width: ORSpace.sm),
            ],
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(item.label, style: t.body.copyWith(color: fg)),
                if (item.detail != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(item.detail!, style: t.caption.copyWith(color: dim, height: 1.4)),
                  ),
              ]),
            ),
            if (item.badge != null)
              Container(
                margin: const EdgeInsets.only(left: ORSpace.sm, top: 1),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: active ? c.onAccent : c.danger,
                  borderRadius: BorderRadius.circular(ORRadius.pill),
                ),
                child: Text(item.badge!,
                    style: t.caption.copyWith(
                        fontSize: 10, fontWeight: FontWeight.w700, color: active ? c.accent : Colors.white)),
              ),
            if (item.shortcut != null)
              Padding(
                padding: const EdgeInsets.only(left: ORSpace.md, top: 1),
                child: Text(item.shortcut!, style: t.label.copyWith(color: dim)),
              ),
            if (item.hasSubmenu)
              Padding(
                padding: const EdgeInsets.only(left: ORSpace.sm),
                child: Icon(AppIcons.chevronRight, size: 18, color: active ? fg : dim),
              ),
          ]),
        ),
      ),
    );
  }
}

/// Cascading menu of any depth: the root panel plus one open submenu per
/// level, each aligned with the row that opened it. Pointer users open
/// submenus by hovering while there is room. A tap opens the next page with
/// a Back row when there is no room for another column.
class ORCascadingMenu extends StatefulWidget {
  const ORCascadingMenu({
    super.key,
    required this.entries,
    this.submenuOnLeft = true,
    this.initialOpen,
    this.width = 240,
    this.submenuWidth = 300,
    this.sliderWidth = 280,
    this.maxHeight = double.infinity,
    this.anchorX,
    this.backLabel = 'Back',
    this.onPanels,
  });

  final List<ORMenuEntry> entries;

  /// Preferred side for submenus and the edge used to align the root.
  final bool submenuOnLeft;
  final int? initialOpen;
  final double width;
  final double submenuWidth;
  final double sliderWidth;

  /// Vertical space from the root panel's top to the viewport's bottom.
  final double maxHeight;

  /// The root edge nearest its trigger, in this menu's local coordinates.
  /// Defaults to the outer edge chosen by [submenuOnLeft].
  final double? anchorX;
  final String backLabel;
  final ValueChanged<List<Rect>>? onPanels;

  @override
  State<ORCascadingMenu> createState() => _OUCascadingMenuState();
}

class _OUCascadingMenuState extends State<ORCascadingMenu> {
  /// Open item index per level; length = number of open submenus.
  late List<int> _path = [if (widget.initialOpen != null) widget.initialOpen!];
  List<double> _tops = const [];
  final _panelKeys = <String, GlobalKey>{};
  final _rowKeys = <String, Map<int, GlobalKey>>{};
  final _scrollPositions = PageStorageBucket();
  final _drillKey = GlobalKey();

  void _reportPanels() {
    if (!mounted || widget.onPanels == null) return;
    final rects = <Rect>[];
    for (final key in [_drillKey, ..._panelKeys.values]) {
      final box = key.currentContext?.findRenderObject();
      if (box is RenderBox && box.attached && box.hasSize) {
        rects.add(box.localToGlobal(Offset.zero) & box.size);
      }
    }
    widget.onPanels!(rects);
  }

  /// Entry lists per level following [path].
  List<List<ORMenuEntry>> _levelsFor(List<int> path) {
    final levels = <List<ORMenuEntry>>[widget.entries];
    for (final i in path) {
      final current = levels.last;
      if (i < 0 || i >= current.length) break;
      final e = current[i];
      if (e is! ORMenuItem || !e.hasSubmenu) break;
      levels.add(e.children!);
    }
    return levels;
  }

  String _idFor(List<int> path, int level) => path.take(level).join('/');

  String _id(int level) => _idFor(_path, level);

  GlobalKey _panelKey(int level) => _panelKeys.putIfAbsent('p:${_id(level)}', GlobalKey.new);

  Map<int, GlobalKey> _rowsFor(int level, List<ORMenuEntry> entries) {
    final keys = _rowKeys.putIfAbsent('r:${_id(level)}', () => {});
    for (var i = 0; i < entries.length; i++) {
      if (entries[i] is ORMenuItem) keys.putIfAbsent(i, GlobalKey.new);
    }
    return keys;
  }

  RenderBox? _panelBox(List<int> path, int level) =>
      _panelKeys['p:${_idFor(path, level)}']?.currentContext?.findRenderObject() as RenderBox?;

  double _maxTop(RenderBox? panel) {
    if (!widget.maxHeight.isFinite) return double.infinity;
    if (panel == null || !panel.hasSize) return 0;
    return math.max(0, widget.maxHeight - panel.size.height);
  }

  List<double> _computeTops(List<int> path) {
    final levels = _levelsFor(path);
    final tops = <double>[0];
    for (var level = 0; level + 1 < levels.length; level++) {
      final panel = _panelBox(path, level);
      final row = _rowKeys['r:${_idFor(path, level)}']?[path[level]]?.currentContext?.findRenderObject() as RenderBox?;
      if (panel == null || row == null || !row.hasSize) break;
      final childPanel = _panelBox(path, level + 1);
      final rowTop = row.localToGlobal(Offset.zero, ancestor: panel).dy;
      final y = _isSingleSlider(levels[level + 1])
          ? rowTop + (row.size.height - (childPanel?.size.height ?? _kSliderCapsuleHeight)) / 2
          : rowTop - _kPanelPad - _kRowMargin;
      tops.add((tops.last + y).clamp(0, _maxTop(childPanel)));
    }
    return tops;
  }

  void _open(int level, int? index) {
    final next = [..._path.take(level), ?index];
    if (listEquals(next, _path)) return;
    setState(() {
      _path = next;
      _tops = _computeTops(next);
    });
  }

  void _measure() {
    if (!mounted) return;
    final tops = _computeTops(_path);
    if (!listEquals(tops, _tops)) setState(() => _tops = tops);
  }

  double _panelWidth(List<ORMenuEntry> entries, int level, double available) =>
      math.min(available, level == 0 ? widget.width : (_isSingleSlider(entries) ? widget.sliderWidth : widget.submenuWidth));

  double _rootLeft(double width, double available) {
    final anchor = widget.anchorX ?? (widget.submenuOnLeft ? available : 0);
    return (anchor - (widget.submenuOnLeft ? width : 0)).clamp(0, available - width);
  }

  List<({double left, double width})> _columnsFor(List<List<ORMenuEntry>> levels, double available) {
    const gap = 2.0;
    final rootWidth = _panelWidth(levels.first, 0, available);
    final rootLeft = _rootLeft(rootWidth, available);
    final columns = [(left: rootLeft, width: rootWidth)];
    var leftEdge = rootLeft;
    var rightEdge = rootLeft + rootWidth;
    var preferLeft = widget.submenuOnLeft;
    for (var level = 1; level < levels.length; level++) {
      final parent = columns.last;
      final width = _panelWidth(levels[level], level, available);
      final left = parent.left - gap - width;
      final right = parent.left + parent.width + gap;
      final fitsLeft = left >= 0 && parent.left <= leftEdge;
      final fitsRight = right + width <= available && parent.left + parent.width >= rightEdge;
      if (!fitsLeft && !fitsRight) break;
      final useLeft = fitsLeft && (preferLeft || !fitsRight);
      final x = useLeft ? left : right;
      columns.add((left: x, width: width));
      leftEdge = math.min(leftEdge, x);
      rightEdge = math.max(rightEdge, x + width);
      preferLeft = useLeft;
    }
    return columns;
  }

  void _hover(int level, int index, ORMenuItem item, double available) {
    if (item.hasSubmenu) {
      final levels = _levelsFor([..._path.take(level), index]);
      if (_columnsFor(levels, available).length == levels.length) {
        _open(level, index);
        return;
      }
    }
    _open(level, null);
  }

  Widget _panel(List<ORMenuEntry> entries, int level, double width, double available) {
    final top = (level < _tops.length ? _tops[level] : 0.0)
        .clamp(0, _maxTop(_panelBox(_path, level)))
        .toDouble();
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        child: NotificationListener<ScrollUpdateNotification>(
          onNotification: (_) {
            if (level < _path.length) {
              WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
            }
            return false;
          },
          child: KeyedSubtree(
            key: _panelKey(level),
            child: ORMenuPanel(
              key: PageStorageKey('panel:${_id(level)}'),
              entries: entries,
              width: width,
              scrollable: widget.maxHeight.isFinite,
              openIndex: level < _path.length ? _path[level] : null,
              rowKeys: _rowsFor(level, entries),
              onHoverItem: (i, item) => _hover(level, i, item, available),
              onItem: (i, item) {
                if (item.hasSubmenu) {
                  _open(level, level < _path.length && _path[level] == i ? null : i);
                }
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _drillDown(List<ORMenuEntry> entries, int level, double available) {
    final width = _panelWidth(entries, level, available);
    return Padding(
      padding: EdgeInsets.only(left: _rootLeft(width, available)),
      child: ConstrainedBox(
        key: _drillKey,
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        child: ORMenuPanel(
          key: PageStorageKey('panel:${_id(level)}'),
          width: width,
          scrollable: widget.maxHeight.isFinite,
          leadingEntry: ORMenuItem(
            label: widget.backLabel,
            icon: AppIcons.chevronLeft,
            onTap: () => _open(level - 1, null),
          ),
          entries: entries,
          onItem: (i, item) {
            if (item.hasSubmenu) _open(level, i);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
      final available = bounds.hasBoundedWidth ? bounds.maxWidth : MediaQuery.sizeOf(context).width;
      if (available == 0 || widget.maxHeight == 0) return const SizedBox.shrink();
      final levels = _levelsFor(_path);
      final columns = _columnsFor(levels, available);
      if (widget.onPanels != null) WidgetsBinding.instance.addPostFrameCallback((_) => _reportPanels());
      return PageStorage(
        bucket: _scrollPositions,
        child: SizedBox(
          width: available,
          child: Stack(
            alignment: Alignment.topLeft,
            children: [
              if (columns.length < levels.length)
                _drillDown(levels.last, levels.length - 1, available)
              else
                for (var level = 0; level < levels.length; level++)
                  Padding(
                    padding: EdgeInsets.only(left: columns[level].left),
                    child: _panel(levels[level], level, columns[level].width, available),
                  ),
            ],
          ),
        ),
      );
    },
  );
}

/// Compact live metrics drawn over the remote picture.
class ORStatsOverlay extends StatelessWidget {
  const ORStatsOverlay({
    super.key,
    required this.lines,
    this.since,
    this.lightBackground = false,
  });
  final List<({String text, bool warning})> lines;
  final DateTime? since;
  final bool lightBackground;

  @override
  Widget build(BuildContext context) {
    final colors = context.or.colors;
    final base = context.or.text.mono.copyWith(
      fontSize: 10,
      height: 1.2,
    );
    final style = base.copyWith(
      color: lightBackground ? colors.statsTextOnLight : colors.statsText,
      shadows: lightBackground
          ? [
              for (final offset in const [
                Offset(-0.48, 0),
                Offset(0.48, 0),
                Offset(0, -0.48),
                Offset(0, 0.48),
              ])
                Shadow(color: colors.statsShadowOnLight, offset: offset, blurRadius: 0.88),
            ]
          : [Shadow(color: colors.statsShadow, blurRadius: 1.4)],
    );
    final warning = base.copyWith(
      color: colors.statsWarning,
      fontWeight: FontWeight.w600,
      shadows: [Shadow(color: colors.statsWarningShadow, blurRadius: 1.5)],
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: colors.statsBackground,
        borderRadius: BorderRadius.circular(ORRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (since case final start?)
            ORElapsedText(since: start, style: style)
          else
            Text('—:—:—', style: style),
          for (final line in lines)
            Text(line.text, style: line.warning ? warning : style),
        ],
      ),
    );
  }
}
