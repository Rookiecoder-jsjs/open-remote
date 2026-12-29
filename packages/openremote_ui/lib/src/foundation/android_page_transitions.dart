// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show PredictiveBackEvent, SwipeEdge;
import 'package:material_ui/material_ui.dart';

/// Android in-app navigation. The system owns the threshold and back-to-home.
class AndroidPageTransitions extends PageTransitionsBuilder {
  const AndroidPageTransitions();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 300);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 315);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => _SlidingPage(
    route: route,
    animation: animation,
    secondary: secondaryAnimation,
    child: child,
  );
}

class _SlidingPage extends StatefulWidget {
  const _SlidingPage({
    required this.route,
    required this.animation,
    required this.secondary,
    required this.child,
  });

  final PageRoute<dynamic> route;
  final Animation<double> animation;
  final Animation<double> secondary;
  final Widget child;

  @override
  State<_SlidingPage> createState() => _SlidingPageState();
}

class _SlidingPageState extends State<_SlidingPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  // Flutter restarts the reverse controller at 1 on commit. Both the moving
  // page and the page behind it must map that value to the same release point.
  static final _release = Expando<double>();
  static const _enter = Cubic(0.18, 0.08, 0.23, 1);

  // ColorOS Settings, 120 Hz: ~230 ms to travel 95% after release.
  static double _remaining(double t) => (1 + t) * math.exp(-t);
  static final _tail = _remaining(19.6 * .315);

  late final Ticker _motion = createTicker(_tick);
  Duration _last = Duration.zero;
  double _target = 0;
  double _distance = 0;
  double _velocity = 0;
  double _width = 0;
  bool _cancelling = false;

  void _animate() {
    if (_motion.isActive) return;
    _last = Duration.zero;
    _motion.start();
  }

  void _tick(Duration elapsed) {
    if (!widget.route.isCurrent || !widget.route.popGestureInProgress) {
      _motion.stop();
      return;
    }
    // Exact critical damping between pointer samples. Integrating by elapsed
    // time keeps the same response at 60, 90 and 120 Hz.
    final dt =
        (elapsed - _last).inMicroseconds / Duration.microsecondsPerSecond;
    _last = elapsed;
    final omega = _cancelling ? 25.0 : 47.0;
    final delta = _distance - _target;
    final b = _velocity + omega * delta;
    final decay = math.exp(-omega * dt);
    _distance = _target + (delta + b * dt) * decay;
    _velocity = (_velocity - omega * b * dt) * decay;
    // During a drag, keep sampling through brief pauses. Stopping as soon
    // as we get within a pixel forces a cold restart on a quick reversal.
    // A completed cancellation can stop at subpixel precision.
    final tolerance = _cancelling ? .0005 : .000003;
    final done = (_distance - _target).abs() < tolerance &&
        _velocity.abs() < tolerance * omega;
    if (done) {
      _motion.stop();
      _distance = _target;
      _velocity = 0;
    }
    widget.route.handleUpdateBackGestureProgress(progress: 1 - _distance);
    if (done && _cancelling) widget.route.handleCancelBackGesture();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _motion.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent event) {
    final route = widget.route;
    if (event.isButtonEvent ||
        !route.isCurrent ||
        !route.popGestureEnabled ||
        route.popGestureInProgress) {
      return false;
    }
    _release[route.navigator!] = null;
    _cancelling = false;
    _target = _distance = _velocity = 0;
    _width = View.of(context).physicalSize.width;
    route.handleStartBackGesture(progress: 1);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent event) {
    // Android supplies physical pixels. Its normalized progress can saturate
    // before the finger reaches the far edge on large displays.
    final x = event.touchOffset?.dx;
    final distance = x != null && _width > 0
        ? (event.swipeEdge == SwipeEdge.left ? x : _width - x) / _width
        : event.progress;
    _target = distance.clamp(0.0, 0.9999);
    _animate();
  }

  @override
  void handleCancelBackGesture() {
    // Flutter otherwise scales the duration by the tiny remaining distance,
    // snapping a short preview back in a single frame.
    _cancelling = true;
    _velocity = _target = 0;
    _animate();
  }

  @override
  void handleCommitBackGesture() {
    _motion.stop();
    _release[widget.route.navigator!] = widget.animation.value;
    widget.route.handleCommitBackGesture();
  }

  double _position(Animation<double> animation) {
    final value = animation.value;
    if (animation.status == AnimationStatus.reverse) {
      final start = widget.route.popGestureInProgress
          ? _release[widget.route.navigator!] ?? 1.0
          : 1.0;
      return start *
          (_remaining(19.6 * .315 * (1 - value)) - _tail) /
          (1 - _tail);
    }
    return widget.route.popGestureInProgress ? value : _enter.transform(value);
  }

  @override
  Widget build(BuildContext context) {
    final front = _position(widget.animation);
    final cover = _position(widget.secondary);
    return FractionalTranslation(
      translation: Offset(1 - front - cover / 3, 0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          // Only paint the backing color while sliding over the route below;
          // once settled, let transparent pages (e.g. Android video underlay)
          // punch through while normal pages keep their own Scaffold fill.
          color: front < 1 ? Theme.of(context).scaffoldBackgroundColor : null,
          boxShadow: front < 1
              ? const [
                  BoxShadow(
                    color: Color(0x33000000),
                    blurRadius: 16,
                    offset: Offset(-3, 0),
                  ),
                ]
              : null,
        ),
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.48 * cover),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
