// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:material_ui/material_ui.dart';

import '../foundation/platform_profile.dart';
import '../foundation/theme.dart';
import '../foundation/tokens.dart';
import 'native_blur.dart';
import 'pressable.dart';

/// Content card: white (or dark) surface, hairline border, no heavy shadow.
class ORCard extends StatelessWidget {
  const ORCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(ORSpace.lg),
    this.onTap,
    this.onLongPress,
    this.radius,
    this.clip = false,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double? radius;
  final bool clip;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final r = BorderRadius.circular(radius ?? context.or.metrics.cardRadius);
    final shadowAlpha = context.or.metrics.isMobileLayout ? 0.0 : 0.04 * (1 - c.darkFactor);
    Widget box(Color overlay) => Container(
          clipBehavior: clip ? Clip.antiAlias : Clip.none,
          decoration: BoxDecoration(
            color: overlay.a == 0 ? c.surface : Color.alphaBlend(overlay, c.surface),
            borderRadius: r,
            border: context.or.metrics.isMobileLayout ? null : Border.all(color: c.border, width: 0.8),
            boxShadow: shadowAlpha <= 0.001
                ? null
                : [
                    BoxShadow(
                      color: const Color(0xFF101828).withValues(alpha: shadowAlpha),
                      blurRadius: 12,
                      offset: const Offset(0, 2),
                    ),
                  ],
          ),
          padding: padding,
          child: child,
        );
    if (onTap == null && onLongPress == null) return box(Colors.transparent);
    return ORPressable(
      onTap: onTap,
      onLongPress: onLongPress,
      builder: (context, s) => TweenAnimationBuilder<double>(
        tween: Tween(end: s.pressed ? 1.0 : s.hovered ? 0.5 : 0.0),
        duration: ORMotion.fast,
        builder: (context, t, _) {
          final overlay = t <= 0.5
              ? Color.lerp(Colors.transparent, c.hover, t * 2)!
              : Color.lerp(c.hover, c.pressed, (t - 0.5) * 2)!;
          return box(overlay);
        },
      ),
    );
  }
}

/// Chrome surface that renders the material effect chosen by the platform
/// profile. Native effects (Liquid Glass, vibrancy, Mica) are drawn by the
/// host window behind a transparent Flutter view; when that is unavailable
/// the same role is approximated in Flutter so layouts never depend on it.
class ORGlass extends StatelessWidget {
  const ORGlass({
    super.key,
    required this.child,
    this.effect,
    this.tintOpacity,
    this.borderRadius = BorderRadius.zero,
    this.padding,
    this.elevated = false,
    this.bottomEdgeOnly = false,
  });

  /// Bars along the window's top edge: hairline at the bottom only (a full
  /// outline shows as a line across the top of the window).
  final bool bottomEdgeOnly;

  final Widget child;

  /// Overrides the profile; normally pick via [ORGlass.sidebar] etc.
  final ORMaterialEffect? effect;
  final double? tintOpacity;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? padding;
  final bool elevated;

  factory ORGlass.popover(
          {Key? key, required Widget child, EdgeInsetsGeometry? padding}) =>
      ORGlass(
        key: key,
        borderRadius: BorderRadius.circular(ORRadius.lg),
        padding: padding,
        elevated: true,
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final profile = context.or.platform;
    final e = effect ?? (elevated ? profile.popover : profile.bar);

    final d = c.darkFactor;
    final (profileTintAlpha, blur, highlight) = switch (e) {
      ORMaterialEffect.liquidGlass => (lerpDouble(0.55, 0.42, d)!, 24.0, true),
      ORMaterialEffect.vibrancy => (lerpDouble(0.70, 0.62, d)!, 30.0, false),
      ORMaterialEffect.mica => (lerpDouble(0.82, 0.86, d)!, 40.0, false),
      ORMaterialEffect.acrylic => (lerpDouble(0.72, 0.70, d)!, 30.0, false),
      ORMaterialEffect.blur => (lerpDouble(0.78, 0.72, d)!, 20.0, false),
      ORMaterialEffect.flat => (1.0, 0.0, false),
    };
    final tintAlpha = tintOpacity ?? profileTintAlpha;
    final base = elevated ? c.surfaceRaised : c.surface;

    // The host already draws this material behind the window: stay almost
    // clear so it shows through, and skip the Flutter blur entirely.
    final nativeRole = profile.nativeBackdrop &&
        !elevated &&
        (e == ORMaterialEffect.liquidGlass || e == ORMaterialEffect.vibrancy || e == ORMaterialEffect.mica);
    if (nativeRole) {
      return ClipRRect(
        borderRadius: borderRadius,
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: base.withValues(alpha: e == ORMaterialEffect.liquidGlass ? 0.08 : 0.0),
            borderRadius: borderRadius,
          ),
          child: child,
        ),
      );
    }

    final nativeBlur =
        (elevated || e == ORMaterialEffect.blur) &&
        ORNativeBlurScope.isActive(context);

    Widget content = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: base.withValues(alpha: tintAlpha),
        borderRadius: borderRadius,
        border: bottomEdgeOnly
            ? Border(bottom: BorderSide(color: c.border.withValues(alpha: 0.8), width: 0.6))
            : Border.all(
                color: highlight
                    ? Colors.white.withValues(alpha: lerpDouble(0.7, 0.16, d)!)
                    : c.border.withValues(alpha: 0.8),
                width: highlight ? 1 : 0.6,
              ),
        gradient: highlight
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: lerpDouble(0.45, 0.10, d)!),
                  base.withValues(alpha: tintAlpha),
                  base.withValues(alpha: tintAlpha * 0.85),
                ],
                stops: const [0, 0.45, 1],
              )
            : null,
      ),
      child: child,
    );
    if (blur > 0 && !nativeBlur) {
      content = BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: content,
      );
    }
    Widget box = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: elevated
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: lerpDouble(0.14, 0.45, d)!),
                  blurRadius: 32,
                  offset: const Offset(0, 12),
                ),
              ]
            : null,
      ),
      child: ClipRRect(borderRadius: borderRadius, child: content),
    );
    if (nativeBlur) {
      box = ORNativeBlurRegion(borderRadius: borderRadius, child: box);
    }
    return box;
  }
}

/// Hairline divider in the design-system colour.
class ORDivider extends StatelessWidget {
  const ORDivider({super.key, this.vertical = false, this.indent = 0});

  final bool vertical;
  final double indent;

  @override
  Widget build(BuildContext context) {
    final color = context.or.colors.divider;
    return vertical
        ? Container(
            width: 1,
            margin: EdgeInsets.symmetric(vertical: indent),
            color: color)
        : Container(
            height: context.or.metrics.isMobileLayout ? 0.5 : 1,
            margin: EdgeInsetsDirectional.only(start: indent),
            color: color);
  }
}
