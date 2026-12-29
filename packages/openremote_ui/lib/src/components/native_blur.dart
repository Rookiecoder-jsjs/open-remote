// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// One floating panel rect that should receive an OS-native behind-overlay
/// Gaussian blur (e.g. macOS `NSVisualEffectView` placed between a native
/// `AppKitView` video surface and Flutter's overlay layer).
@immutable
class ORBlurPanel {
  const ORBlurPanel({
    required this.rect,
    required this.radius,
    this.opacity = 1.0,
    double? topLeft,
    double? topRight,
    double? bottomRight,
    double? bottomLeft,
  }) : topLeft = topLeft ?? radius,
       topRight = topRight ?? radius,
       bottomRight = bottomRight ?? radius,
       bottomLeft = bottomLeft ?? radius;

  final Rect rect;
  final double radius;
  final double topLeft;
  final double topRight;
  final double bottomRight;
  final double bottomLeft;
  final double opacity;

  Map<String, double> toMap() => {
        'x': rect.left,
        'y': rect.top,
        'width': rect.width,
        'height': rect.height,
        'radius': radius,
        'radiusTL': topLeft,
        'radiusTR': topRight,
        'radiusBR': bottomRight,
        'radiusBL': bottomLeft,
        'opacity': opacity,
      };

  // A quarter of a logical pixel can move a native window by a full pixel.
  bool closeTo(ORBlurPanel other) =>
      rect == other.rect &&
      radius == other.radius &&
      topLeft == other.topLeft &&
      topRight == other.topRight &&
      bottomRight == other.bottomRight &&
      bottomLeft == other.bottomLeft &&
      (opacity - other.opacity).abs() < 0.005;
}

/// Collects live [ORBlurPanel] regions within a window and flushes them in one
/// batched call per frame when geometry or opacity changes.
class ORNativeBlurController extends ChangeNotifier {
  ORNativeBlurController({required this.onPanels});

  final void Function(List<ORBlurPanel> panels) onPanels;

  final Map<Object, ORBlurPanel? Function()> _entries = {};
  List<ORBlurPanel> _lastSent = const [];
  bool _active = false;
  bool _scheduled = false;
  bool _disposed = false;

  /// True while a native platform view beneath Flutter overlays requires native
  /// blur backdrops instead of Flutter's [BackdropFilter].
  bool get active => _active;

  set active(bool value) {
    if (_disposed || _active == value) return;
    _active = value;
    notifyListeners();
    if (!_active) {
      _send(const []);
    } else {
      scheduleSync();
    }
  }

  void register(Object token, ORBlurPanel? Function() measure) {
    if (_disposed) return;
    _entries[token] = measure;
    scheduleSync();
  }

  void unregister(Object token) {
    if (_disposed) return;
    if (_entries.remove(token) != null) {
      scheduleSync();
    }
  }

  void scheduleSync() {
    if (_disposed || !_active || _scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _flush());
  }

  void _flush() {
    _scheduled = false;
    if (_disposed) return;
    if (!_active) {
      _send(const []);
      return;
    }
    final panels = <ORBlurPanel>[];
    for (final measure in _entries.values) {
      final panel = measure();
      if (panel != null &&
          panel.rect.isFinite &&
          panel.rect.width > 0.5 &&
          panel.rect.height > 0.5 &&
          panel.opacity > 0.01) {
        panels.add(panel);
      }
    }
    _send(panels);
  }

  void _send(List<ORBlurPanel> panels) {
    if (_samePanels(_lastSent, panels)) return;
    _lastSent = List.unmodifiable(panels);
    onPanels(_lastSent);
  }

  static bool _samePanels(List<ORBlurPanel> a, List<ORBlurPanel> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!a[i].closeTo(b[i])) return false;
    }
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    _entries.clear();
    if (_lastSent.isNotEmpty) {
      _lastSent = const [];
      onPanels(const []);
    }
    super.dispose();
  }
}

/// Exposes an [ORNativeBlurController] above the window's [Navigator] so both
/// in-tree overlays and modal popover routes share native blur tracking.
class ORNativeBlurScope extends InheritedNotifier<ORNativeBlurController> {
  const ORNativeBlurScope({
    super.key,
    required ORNativeBlurController controller,
    required super.child,
  }) : super(notifier: controller);

  /// Whether floating panels in this subtree should register for native blur
  /// instead of painting a Flutter [BackdropFilter]. Subscribes to changes.
  static bool isActive(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ORNativeBlurScope>()
          ?.notifier
          ?.active ==
      true;

  /// Returns the controller without registering a rebuild dependency.
  static ORNativeBlurController? maybeControllerOf(BuildContext context) =>
      context
          .getInheritedWidgetOfExactType<ORNativeBlurScope>()
          ?.notifier;
}

/// Animated backdrop opacity propagated by optical reveal/popover transitions
/// so native blur views fade in and out in lockstep with Flutter surfaces.
class ORBlurOpacityScope extends InheritedWidget {
  const ORBlurOpacityScope({
    super.key,
    required this.opacity,
    required super.child,
  });

  final double opacity;

  static double of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ORBlurOpacityScope>()
          ?.opacity ??
      1.0;

  @override
  bool updateShouldNotify(ORBlurOpacityScope oldWidget) =>
      oldWidget.opacity != opacity;
}

/// Registers its transformed global bounding box with [ORNativeBlurScope]
/// whenever native blur is active.
class ORNativeBlurRegion extends StatefulWidget {
  const ORNativeBlurRegion({
    super.key,
    required this.borderRadius,
    required this.child,
    this.inset = EdgeInsets.zero,
    this.opacity,
  });

  final BorderRadius borderRadius;
  final EdgeInsets inset;
  final double? opacity;
  final Widget child;

  @override
  State<ORNativeBlurRegion> createState() => _ORNativeBlurRegionState();
}

class _ORNativeBlurRegionState extends State<ORNativeBlurRegion> {
  final _token = Object();
  final _boxKey = GlobalKey();
  ORNativeBlurController? _controller;
  double _effectiveOpacity = 1.0;

  ORBlurPanel? _measure() {
    if (!mounted) return null;
    final box = _boxKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) {
      return null;
    }
    final local = widget.inset.deflateRect(Offset.zero & box.size);
    if (local.width <= 0 || local.height <= 0) return null;
    final transform = box.getTransformTo(null);
    final rect = MatrixUtils.transformRect(transform, local);
    if (!rect.isFinite || rect.isEmpty) return null;
    // AnimatedSlide moves the panel behind a stationary ClipRect. A native
    // window doesn't inherit that clip and would otherwise cover the dock.
    var visible = rect;
    for (var parent = box.parent; parent != null; parent = parent.parent) {
      if (parent is! RenderClipRect || parent.clipBehavior == Clip.none) {
        continue;
      }
      final clip =
          parent.clipper?.getClip(parent.size) ?? Offset.zero & parent.size;
      visible = visible.intersect(
        MatrixUtils.transformRect(parent.getTransformTo(null), clip),
      );
      if (visible.isEmpty) return null;
    }
    // Match ClipRRect's normalization before applying the reveal transform.
    // In particular, a pill's nominal 999 is never its painted radius.
    final corners = widget.borderRadius.toRRect(local).scaleRadii();
    final scale = math.min(
      rect.width / local.width,
      rect.height / local.height,
    );
    final tl = visible.topLeft == rect.topLeft
        ? corners.tlRadiusX * scale
        : 0.0;
    final tr = visible.topRight == rect.topRight
        ? corners.trRadiusX * scale
        : 0.0;
    final br = visible.bottomRight == rect.bottomRight
        ? corners.brRadiusX * scale
        : 0.0;
    final bl = visible.bottomLeft == rect.bottomLeft
        ? corners.blRadiusX * scale
        : 0.0;
    return ORBlurPanel(
      rect: visible,
      radius: math.max(math.max(tl, tr), math.max(bl, br)),
      topLeft: tl,
      topRight: tr,
      bottomRight: br,
      bottomLeft: bl,
      opacity: _effectiveOpacity.clamp(0.0, 1.0),
    );
  }

  void _syncRegistration() {
    final active = _controller?.active == true;
    if (active) {
      _controller!.register(_token, _measure);
    } else {
      _controller?.unregister(_token);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextController = context
        .dependOnInheritedWidgetOfExactType<ORNativeBlurScope>()
        ?.notifier;
    if (_controller != nextController) {
      _controller?.unregister(_token);
      _controller = nextController;
    }
    _effectiveOpacity = widget.opacity ?? ORBlurOpacityScope.of(context);
    _syncRegistration();
  }

  @override
  void didUpdateWidget(ORNativeBlurRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    _effectiveOpacity = widget.opacity ?? ORBlurOpacityScope.of(context);
    _syncRegistration();
  }

  @override
  void dispose() {
    _controller?.unregister(_token);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_controller?.active != true) return widget.child;
    return _ORBlurPaintObserver(
      key: _boxKey,
      onPaint: _controller!.scheduleSync,
      child: widget.child,
    );
  }
}

class _ORBlurPaintObserver extends SingleChildRenderObjectWidget {
  const _ORBlurPaintObserver({
    super.key,
    required this.onPaint,
    required super.child,
  });

  final VoidCallback onPaint;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderORBlurPaintObserver(onPaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderORBlurPaintObserver renderObject,
  ) {
    renderObject.onPaint = onPaint;
  }
}

class _RenderORBlurPaintObserver extends RenderProxyBox {
  _RenderORBlurPaintObserver(this.onPaint);

  VoidCallback onPaint;
  VoidCallback? _removeObserver;

  @override
  void performLayout() {
    super.performLayout();
    onPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    // An ancestor can move a retained layer without repainting this subtree.
    _removeObserver?.call();
    _removeObserver = context.addCompositionCallback((_) => onPaint());
    super.paint(context, offset);
  }

  @override
  void detach() {
    _removeObserver?.call();
    _removeObserver = null;
    super.detach();
  }
}
