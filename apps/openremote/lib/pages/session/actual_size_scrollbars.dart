// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

/// A local control along an overflowing edge of the remote video.
class ActualSizeScrollbar extends StatefulWidget {
  const ActualSizeScrollbar({
    super.key,
    required this.axis,
    required this.extent,
    required this.offset,
    required this.onScrollProgress,
    required this.onDraggingChanged,
  });

  static const double thickness = 12;

  // A gutter on one axis may make the other axis scrollable too. Reserve
  // the space outside the picture so even the last pixel stays clickable.
  static Size viewport(Size box, Size content) {
    if (box.shortestSide <= thickness * 2) return box;
    final wide = content.width > box.width;
    final tall = content.height > box.height;
    final horizontal = wide || (tall && content.width > box.width - thickness);
    final vertical = tall || (wide && content.height > box.height - thickness);
    return Size(box.width - (vertical ? thickness : 0), box.height - (horizontal ? thickness : 0));
  }

  final Axis axis;
  final double extent;
  final double offset;
  final ValueChanged<double> onScrollProgress;
  final ValueChanged<bool> onDraggingChanged;

  @override
  State<ActualSizeScrollbar> createState() => _ActualSizeScrollbarState();
}

class _ActualSizeScrollbarState extends State<ActualSizeScrollbar> {
  bool _hovered = false;
  bool get _dragging => _activePointer != null;
  int? _activePointer;
  double _dragStartAxisPos = 0.0;
  double _dragStartThumbOffset = 0.0;

  @override
  void dispose() {
    if (_activePointer != null) {
      _activePointer = null;
      final endDrag = widget.onDraggingChanged;
      WidgetsBinding.instance.addPostFrameCallback((_) => endDrag(false));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.or.colors;
    final isHorizontal = widget.axis == Axis.horizontal;
    return LayoutBuilder(
      builder: (context, constraints) {
        const inset = 2.0;
        final viewport = isHorizontal ? constraints.maxWidth : constraints.maxHeight;
        final trackLength = math.max(0.0, viewport - 2 * inset);
        final thumbLength = (trackLength * viewport / widget.extent)
            .clamp(math.min(32.0, trackLength * .75), trackLength)
            .toDouble();
        final thumbTravel = trackLength - thumbLength;
        final maxScroll = widget.extent - viewport;
        final thumbOffset = maxScroll > 0
            ? thumbTravel * (widget.offset / maxScroll).clamp(0.0, 1.0)
            : 0.0;

        double axisCoord(Offset local) => isHorizontal ? local.dx : local.dy;

        void handleDown(PointerDownEvent e) {
          if (_dragging || e.buttons & kPrimaryButton == 0 || thumbTravel <= 0) return;
          setState(() => _activePointer = e.pointer);
          widget.onDraggingChanged(true);
          _dragStartAxisPos = axisCoord(e.localPosition);
          final pos = _dragStartAxisPos - inset;
          _dragStartThumbOffset = thumbOffset;
          if (pos < thumbOffset || pos > thumbOffset + thumbLength) {
            _dragStartThumbOffset = (pos - thumbLength / 2).clamp(0.0, thumbTravel);
            widget.onScrollProgress(_dragStartThumbOffset / thumbTravel);
          }
        }

        void handleMove(PointerMoveEvent e) {
          if (_activePointer != e.pointer || thumbTravel <= 0) return;
          final next = _dragStartThumbOffset + axisCoord(e.localPosition) - _dragStartAxisPos;
          widget.onScrollProgress((next / thumbTravel).clamp(0.0, 1.0));
        }

        void handleEnd(PointerEvent e) {
          if (_activePointer != e.pointer) return;
          setState(() => _activePointer = null);
          widget.onDraggingChanged(false);
        }

        final active = _hovered || _dragging;
        return MouseRegion(
          cursor: SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: handleDown,
            onPointerMove: handleMove,
            onPointerUp: handleEnd,
            onPointerCancel: handleEnd,
            child: ColoredBox(
              key: ValueKey('actual-size-${widget.axis.name}-gutter'),
              color: colors.surfaceMuted,
              child: Padding(
                padding: const EdgeInsets.all(inset),
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: AnimatedContainer(
                        key: ValueKey('actual-size-${widget.axis.name}-track'),
                        duration: ORMotion.fast,
                        decoration: BoxDecoration(
                          color: active ? colors.border : colors.divider,
                          borderRadius: BorderRadius.circular(ORRadius.pill),
                        ),
                      ),
                    ),
                    if (thumbLength > 0)
                      Positioned(
                        left: isHorizontal ? thumbOffset : 0,
                        top: isHorizontal ? 0 : thumbOffset,
                        width: isHorizontal ? thumbLength : null,
                        height: isHorizontal ? null : thumbLength,
                        right: isHorizontal ? null : 0,
                        bottom: isHorizontal ? 0 : null,
                        child: AnimatedContainer(
                          key: ValueKey('actual-size-${widget.axis.name}-thumb'),
                          duration: _dragging ? Duration.zero : ORMotion.fast,
                          decoration: BoxDecoration(
                            color: active ? colors.textSecondary : colors.textTertiary,
                            borderRadius: BorderRadius.circular(ORRadius.pill),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
