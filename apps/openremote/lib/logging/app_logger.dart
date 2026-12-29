// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:io';
import 'dart:ui'
    show AppLifecycleState, FramePhase, FrameTiming, PlatformDispatcher;

import 'package:flutter/services.dart' show MethodChannel;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/widgets.dart'
    show WidgetsBindingObserver, WidgetsBinding;
import 'package:openremote_native/diagnostic_io.dart';

import 'ui_jank_monitor.dart';

class AppLogger with WidgetsBindingObserver {
  static final _instance = AppLogger();
  static final frames = UiJankMonitor(onBurst: (kv) => log('jank_burst', kv));
  static String? Function()? stall;
  // Each desktop session window owns its own Flutter engine.
  static void Function()? finishViewer;

  static Future<void> closeSession() async {
    if (!_started) return;
    finishViewer?.call();
    await DiagnosticIO.instance.drain();
  }
  static bool get enabled => _started;
  static bool _started = false;

  static void start({bool secondaryWindow = false}) {
    if (kIsWeb || _started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(_instance);
    SchedulerBinding.instance.addTimingsCallback(_timings);
    _startWriter(secondaryWindow).ignore();
    log('start');
  }

  static void log(String event, [Map<String, Object> kv = const {}]) {
    if (!_started) return;
    DiagnosticIO.instance.event(event, kv, error: event == 'session_error');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    log(state.name);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      DiagnosticIO.instance.flush();
    }
  }

  static Future<void> _startWriter(bool secondaryWindow) async {
    final mobile = Platform.isIOS || Platform.isAndroid;
    final path = mobile
        ? await const MethodChannel('openremote_native')
              .invokeMethod<String>('logDirectory')
        : desktopLogs;
    await DiagnosticIO.instance.start(
      path,
      mobile: mobile,
      secondaryWindow: secondaryWindow,
    );
  }

  static void _timings(List<FrameTiming> frames) {
    final hz =
        PlatformDispatcher.instance.views.firstOrNull?.display.refreshRate ??
        60;
    for (final f in frames) {
      AppLogger.frames.sample(
        f.timestampInMicroseconds(FramePhase.vsyncStart) ~/ 1000,
        f.buildDuration.inMicroseconds,
        f.rasterDuration.inMicroseconds,
        f.totalSpan.inMicroseconds,
        f.vsyncOverhead.inMicroseconds,
        hz,
      );
    }
  }
}
