// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:openremote_native/openremote_native.dart';

/// The picture only. Keep menus and the stats themselves out of the sample.
class StatsPicture extends SingleChildRenderObjectWidget {
  const StatsPicture({super.key, required super.child});

  @override
  RenderStatsPicture createRenderObject(BuildContext context) =>
      RenderStatsPicture();
}

/// Platform views don't appear in Flutter layer snapshots. Mark their painted
/// location, so zoom, letterboxing and detached windows use the right crop.
class StatsNativeVideo extends StatelessWidget {
  const StatsNativeVideo({super.key, required this.id, required this.child});

  final String id;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      AnnotatedRegion<_Video>(value: (id: id, context: context), child: child);
}

typedef _Video = ({String id, BuildContext context});

class RenderStatsPicture extends RenderRepaintBoundary {
  Future<int?> sample(RenderBox overlay) async {
    final picture = layer as OffsetLayer?;
    if (picture == null || !picture.attached || !hasSize || !overlay.hasSize) {
      return null;
    }
    final start = overlay.localToGlobal(Offset.zero);
    final end = overlay.localToGlobal(overlay.size.bottomRight(Offset.zero));
    final rect = Rect.fromPoints(globalToLocal(start), globalToLocal(end));
    if (!rect.isFinite || rect.isEmpty) return null;
    // Black bars fill the viewport outside the remote picture.
    if (!size.contains(rect.center)) return 0;
    final video = picture.find<_Video>(rect.center + picture.offset);
    if (video != null) {
      if (!video.context.mounted) return null;
      final box = video.context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize || box.size.isEmpty) return null;
      final a = box.globalToLocal(start), b = box.globalToLocal(end);
      final crop = Rect.fromLTRB(
        a.dx / box.size.width,
        a.dy / box.size.height,
        b.dx / box.size.width,
        b.dy / box.size.height,
      ).intersect(const Rect.fromLTWH(0, 0, 1, 1));
      if (!crop.isFinite || crop.isEmpty) return null;
      return ORRemote.viewerRegionLuma(video.id, crop);
    }

    // Rasterize just this region at thumbnail resolution, never a full frame.
    final image = await picture.toImage(
      rect,
      pixelRatio: 18 / rect.longestSide,
    );
    try {
      final rgba = await image.toByteData();
      if (rgba == null) return null;
      final values = <int>[];
      for (var i = 0; i < rgba.lengthInBytes; i += 4) {
        values.add(
          (54 * rgba.getUint8(i) +
                  183 * rgba.getUint8(i + 1) +
                  19 * rgba.getUint8(i + 2)) >>
              8,
        );
      }
      values.sort();
      return values[values.length ~/ 2];
    } finally {
      image.dispose();
    }
  }
}

/// The raw picture threshold is 156 (about 145 through the 8% panel).
/// Keep the current tone near the threshold and ignore isolated bright frames.
class StatsContrast extends StatefulWidget {
  const StatsContrast({
    super.key,
    required this.picture,
    required this.builder,
  });

  final GlobalKey picture;
  final Widget Function(bool lightBackground) builder;

  @override
  State<StatsContrast> createState() => _StatsContrastState();
}

class _StatsContrastState extends State<StatsContrast> {
  bool? _light;
  bool _pending = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sample());
  }

  Future<void> _sample() async {
    if (!mounted) return;
    final picture = widget.picture;
    try {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == AppLifecycleState.paused ||
          lifecycle == AppLifecycleState.hidden ||
          !TickerMode.valuesOf(context).enabled) {
        _pending = false;
        return;
      }
      final box = picture.currentContext?.findRenderObject();
      final overlay = context.findRenderObject();
      if (box is! RenderStatsPicture || overlay is! RenderBox) {
        _pending = false;
        return;
      }
      final luma = await box.sample(overlay);
      if (!mounted) return;
      if (widget.picture != picture || !box.attached || luma == null) {
        _pending = false;
        return;
      }
      final next = switch (_light) {
        null => luma >= 156,
        true => luma >= 140,
        false => luma >= 172,
      };
      if (_light == null || (_pending && next != _light)) {
        setState(() => _light = next);
      }
      _pending = next != _light;
    } on Exception {
      // A surface may disappear between layout and readback during reconnect.
      _pending = false;
    } finally {
      // A slow GPU readback must never queue more work behind it.
      if (mounted) _timer = Timer(const Duration(milliseconds: 400), _sample);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_light ?? false);
}
