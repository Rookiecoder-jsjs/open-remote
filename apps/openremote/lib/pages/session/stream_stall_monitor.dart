// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../logging/app_logger.dart';
import '../../logging/stages.dart';
import '../../logging/session_data.dart' show ViewerSummary;
import '../../logging/environment.dart';

enum StreamStallReason {
  bandwidthDrop,
  slowVideo,
  decoderOutput,
  connectionInterrupted,
  telemetryGap,
}

class _StreamIncident {
  _StreamIncident(
    this.reason,
    this.detected,
    this.detectedUtc,
    this.lead,
    this.bandwidthRecoveryBps,
    this.video,
  );

  final StreamStallReason reason;
  final Duration detected;
  final DateTime detectedUtc;
  final List<Map<String, Object>> lead;
  final double bandwidthRecoveryBps;
  final Map<String, Object> video;
  final ListQueue<Map<String, Object>> firstAfter = ListQueue();
  Duration? recovered;
  bool dismissed = false;
}

typedef _RouteWindow = ({double fps, double? rtt, double? targetBps});

/// Keeps a bounded, allowlisted timeline on the viewing device.
class StreamStallMonitor extends ChangeNotifier {
  StreamStallMonitor({required this._foreground, Duration Function()? clock})
    : _elapsed = clock ?? _newClock();

  static Duration Function() _newClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  static const _history = Duration(seconds: 30);
  static const _confirm = Duration(seconds: 4);
  static const _telemetryTimeout = Duration(seconds: 6);
  static const _tailBeforeNotice = Duration(seconds: 10);
  static const _initialTail = Duration(seconds: 15);
  static const _sampleLimit = 256;

  final bool Function() _foreground;
  final Duration Function() _elapsed;
  final _recent = ListQueue<Map<String, Object>>();
  final _baseline = ListQueue<_RouteWindow>();
  Timer? _timer;
  bool _hasVideo = false;
  bool _showNotice = false;
  bool _wasForeground = false;
  bool _seenForeground = false;
  Duration? _lastRoute;
  Duration? _lastHost;
  Duration? _lastHostVideo;
  Duration? _lastOutput;
  bool _recovering = false;
  bool _mainVideoPaused = false;
  Duration? _badSince;
  Duration? _healthySince;
  Duration _settleUntil = Duration.zero;
  Map<String, Object>? _host;
  double? _outputFps;
  double? _receiveIntervalMs;
  final _video = <String, Object>{};
  final _largeGaps = ListQueue<Duration>();
  final _hostSendGaps = ListQueue<({Duration at, double ms})>();
  final _deliveryRatios = ListQueue<double>();
  static const _codecs = {'h264', 'h265', 'av1', 'h265-hdr', 'h265-444', 'rgb'};
  static const _encoderBackends = {
    'nvenc-sdk', 'amf', 'ffmpeg-amf', 'ffmpeg-nvenc', 'ffmpeg-qsv',
    'mft', 'software', 'videotoolbox', 'mediacodec', 'vaapi',
  };
  static final _relayId = RegExp(r'^[0-9a-f]{12}$');
  static final _encoderText = RegExp(r'^[A-Za-z0-9 ._:/()+·-]{1,96}$');
  static final _fallbackReasonText = RegExp(r'^[a-zA-Z0-9._:>,/-]{1,120}$');
  static final _gpuNameText = RegExp(r'^[A-Za-z0-9 ._:/()+™®\[\]-]{1,96}$');
  static final _driverVersionText = RegExp(r'^[0-9][0-9A-Za-z._ -]{0,47}$');
  StreamStallReason? _candidate;
  _StreamIncident? _incident;

  StreamStallReason? get notice {
    final incident = _incident;
    return _showNotice && incident != null && !incident.dismissed
        ? incident.reason
        : null;
  }

  // This bounded session clock survives viewer replacement and stall resets.
  // Never record arbitrary error text, peer fields, device names or addresses.
  final _timeline = ListQueue<Map<String, Object>>();
  int _attempt = 0;
  String? _loggedRoute;
  bool _gotSize = false;
  List<Map<String, Object>> get connectionTimeline => _timeline.toList();
  void _stage(String stage, [int? coreMs]) {
    AppLogger.frames.phase = stage;
    AppLogger.frames.route = stage == 'session_ended' ? 'main' : 'session';
    AppLogger.log(stage, {'attempt': _attempt, 'coreMs': ?coreMs});
    final entry = <String,Object>{
      'atMs': _elapsed().inMilliseconds,
      'attempt': _attempt,
      'stage': stage,
      if (coreMs != null && coreMs >= 0)
        (stage.endsWith('_duration') ? 'durationMs' : 'coreMs'): coreMs,
    };
    if (_timeline.length == 192) _timeline.removeFirst();
    _timeline.add(entry);
    if (defaultTargetPlatform == TargetPlatform.android) {
      debugPrintSynchronously('ORRecovery ${jsonEncode(entry)}');
    }
  }

  void recordErrorPage() => _stage('error_page');

  ViewerSummary? _summary;
  void beginConnection({bool rebuilding = false}) {
    if (AppLogger.enabled && (_summary == null || _summary!.ended)) {
      AppLogger.finishViewer = _finishViewer;
      _summary = ViewerSummary(AppLogger.log, _elapsed());
      logSessionStart('viewer');
    }
    _attempt++;
    _loggedRoute = null;
    _gotSize = false;
    if (rebuilding) {
      _summary?.rebuilding();
      _stage('rebuild');
    }
    _stage('viewer_start');
    _video.clear();
    _hasVideo = false;
    _recovering = false;
    _clearBaseline();
    _record('viewerStarted');
  }

  void _clearBaseline() {
    _resetMeasurements();
    _incident = null;
    _recent.clear();
    if (_showNotice) {
      _showNotice = false;
      notifyListeners();
    }
  }

  void pauseForRecovery() {
    _recovering = true;
    _clearBaseline();
  }

  /// Suppresses main-stream stall alerts while independent window mode pauses
  /// the desktop video track; starts a clean baseline on resume.
  void setMainVideoPaused(bool paused) {
    if (_mainVideoPaused == paused) return;
    _mainVideoPaused = paused;
    if (paused) {
      _resetMeasurements();
    } else {
      settingsChanged();
    }
  }

  /// A deliberate display or quality change starts a new measurement baseline.
  void settingsChanged() {
    _largeGaps.clear();
    _hostSendGaps.clear();
    _deliveryRatios.clear();
    _settleUntil = _elapsed() + _confirm;
    _lastRoute = null;
    _baseline.clear();
    _badSince = null;
    _candidate = null;
    _healthySince = null;
    _record('settingsChanging');
  }

  void _resetMeasurements() {
    _lastRoute = null;
    _lastHost = null;
    _lastHostVideo = null;
    _lastOutput = null;
    _host = null;
    _outputFps = null;
    _receiveIntervalMs = null;
    _largeGaps.clear();
    _hostSendGaps.clear();
    _deliveryRatios.clear();
    _settleUntil = Duration.zero;
    _badSince = null;
    _candidate = null;
    _healthySince = null;
    _baseline.clear();
  }

  bool _isForeground() {
    final active = _foreground();
    if (active != _wasForeground) {
      final returning = active && _seenForeground;
      _wasForeground = active;
      if (active) _seenForeground = true;
      _resetMeasurements();
      if (returning) _settleUntil = _elapsed() + _confirm;
      _record(active ? 'foreground' : 'background');
    }
    return active;
  }

  void event(Map<String, Object?> event, {bool adjusting = false}) {
    final now = _elapsed();
    _summary?.observe(event, now);
    if (event['error'] == 'microphone-permission-denied' ||
        event['errorCode'] == 'microphone-permission-denied') {
      denied('mic', 'viewer');
    }
    final active = _isForeground();
    if (event['kind'] == 'route') {
      final route = event['route'];
      if (route is String && (route == 'direct' || route == 'relay') && route != _loggedRoute) {
        _loggedRoute = route;
        _stage('route_$route');
        const types = {'host', 'srflx', 'prflx', 'relay'};
        final local = event['localCandidateType'];
        final remote = event['remoteCandidateType'];
        final relayed = local == 'relay' || remote == 'relay';
        if (types.contains(local) && types.contains(remote) &&
            relayed == (route == 'relay')) {
          _stage('pair_${local}_$remote');
        }
      }
    }
    switch (event['kind']) {
      case 'startup-stage':
        final stage = event['stage'];
        if (stage is String &&
            (connectionStages.contains(stage) ||
                (stage.startsWith('backup_') && dialStages.contains(stage.substring(7))))) {
          final ms = event['elapsedMs'];
          _stage(stage, ms is int ? ms : null);
        }
      case 'video-output-first':
        _stage('first_decoder_output');
      case 'video-size':
        if (!_gotSize) _stage('video_size');
        _gotSize = true;
        _hasVideo = true;
        _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => check());
        final size = _numbers(event, const ['width', 'height']);
        _video.addAll(size);
        _record('videoSize', size);
      case 'state':
        switch (event['state']) {
          case 'connected':
            if (_recovering) {
              _recovering = false;
              _resetMeasurements();
              _settleUntil = now + _confirm;
            }
            _lastRoute = null;
            _record('connected');
          case 'recovering':
            _stage('recovering');
            pauseForRecovery();
            _record('recovering');
        }
      case 'ended' || 'error':
        if (event['errorCode'] == 'session_rejoin') {
          _stage('rejoin_requested');
        } else {
          _stage(event['kind'] == 'ended' ? 'session_ended' : 'session_error');
        }
        _hasVideo = false;
        _timer?.cancel();
        _timer = null;
        pauseForRecovery();
      default:
        if (active && !_recovering) _sample(event, now, adjusting);
    }
  }

  void _sample(Map<String, Object?> event, Duration now, bool adjusting) {
    switch (event['kind']) {
      case 'stream-health':
        if (event['streamHealth'] case final Map sample) {
          _host = {
            ..._numbers(sample, const [
              'estimateBps',
              'encoderTargetBps',
              'ceilingBps',
              'pendingTargetBps',
              'sentVideoBps',
              'pacedVideoBps',
              'healthSequence',
              'qualityBufferedBytes',
              'healthQueueSkips',
              'qualitySendErrors',
              'pacerBps',
              'pacerQueueBytes',
              'lossPermille',
              'captureFps',
              'encodeFps',
              'sentFps',
              'largestSendGapMs',
              'nackCount',
              'pliCount',
              'firCount',
              'keyframeRequests',
              'packetsLost',
              'width',
              'height',
            ]),
            for (final key in const [
              'applicationLimited',
              'targetConfirmed',
              'estimateStale',
              'capturePaused',
              'changingVideo',
            ])
              if (sample[key] case final bool value) key: value,
          };
          _host!.addAll(_enums(sample, const {
            'codec': _codecs,
            'gccUsage': {'normal', 'overuse', 'underuse'},
          }));
          for (final key in const ['width', 'height', 'codec']) {
            if (_host![key] case final value?) _video[key] = value;
          }
          _lastHost = now;
          if (_number(_host!['largestSendGapMs']) case final sendGap?) {
            _hostSendGaps.add((at: now, ms: sendGap));
            if (_hostSendGaps.length > 4) _hostSendGaps.removeFirst();
          }
          _record('hostRate', _host!);
        }
      case 'route':
        // Both host samples travel over quality-v1. The local ICE stats
        // timer survives a blocked channel. Never infer zero loss or a
        // stationary desktop from a missing sample, or replace slowVideo.
        _record('receive', {
          if (_lastHost case final last?) ...{
            'hostRateAgeMs': (now - last).inMilliseconds,
            'hostRateMissing': !_fresh(now, last),
          },
          if (_lastHostVideo case final last?) ...{
            'hostVideoAgeMs': (now - last).inMilliseconds,
            'hostVideoMissing': !_fresh(now, last),
          },
          if (event['relayId'] case final String id
              when event['route'] == 'relay' && _relayId.hasMatch(id))
            'relayId': id,
          ..._numbers(event, const ['rtt', 'videoFps', 'videoKbps', 'loss']),
          ..._enums(event, const {
            'networkType': {'wifi', 'cellular', 'ethernet', 'unknown'},
            'route': {'direct', 'relay'},
            'routeProtocol': {'udp', 'tcp'},
            'localRelayProtocol': {'udp', 'tcp', 'tls'},
            'localCandidateType': {'host', 'srflx', 'prflx', 'relay'},
            'remoteCandidateType': {'host', 'srflx', 'prflx', 'relay'},
          }),
        });
        if (_number(event['videoFps']) case final fps?) {
          _route(event, now, fps, adjusting);
        }
      case 'local-frame-stats':
        _outputFps = _number(event['outputFps']);
        _receiveIntervalMs = _number(event['receiveIntervalMs']);
        _lastOutput = now;
        final outputGap = _number(event['largestOutputGapMs']) ?? 0;
        if (outputGap >= 500) {
          while (_hostSendGaps.isNotEmpty &&
              now - _hostSendGaps.first.at > const Duration(seconds: 3)) {
            _hostSendGaps.removeFirst();
          }
          final hostGap = _hostSendGaps.isEmpty
              ? null
              : _hostSendGaps.map((g) => g.ms).reduce(math.max);
          // Only count a >=500 ms output gap when at least 300 ms occurred
          // after the host sent frames (excluding source-side desktop pauses).
          if (hostGap == null || outputGap - hostGap >= 300) {
            _largeGaps.add(now);
            if (_largeGaps.length > 3) _largeGaps.removeFirst();
          }
        }
        _record('localVideo', {
          ..._numbers(event, const [
            'decodeMs',
            'displayMs',
            'outputFps',
            'largestOutputGapMs',
            'outputGapsOver100Ms',
            'frameLatencyMs',
            'frameLatencyErrorMs',
            'receiveIntervalMs',
          ]),
          ..._enums(event, const {
            'frameLatencySource': {'s', 'd', 'c'},
            'frameLatencyEndpoint': {'surface', 'callback'},
          }),
        });
      case 'frame-stats':
        _lastHostVideo = now;
        final encoderMeta = _encoderTelemetry(event);
        _video.addAll(encoderMeta);
        _record('hostVideo', {
          ..._numbers(event, const [
            'presentFps',
            'captureMs',
            'encodeMs',
            'sendMs',
            'assembleMs',
            'senderIntervalMs',
          ]),
          ..._enums(event, const {
            'captureSource': {'sck', 'dxgi', 'wgc'},
          }),
          ...encoderMeta,
        });
      case 'capture-state':
        final encoderMeta = _encoderTelemetry(event);
        _video.addAll(encoderMeta);
        if (encoderMeta.isNotEmpty) {
          _record('capture-state', encoderMeta);
        }
      case 'quality-ready' || 'video-applied' || 'quality-applied':
        final encoderMeta = _encoderTelemetry(event);
        if (event['hostEnv'] case final Map env) {
          encoderMeta.addAll(_gpuFromHostEnv(env));
        }
        if (event['kind'] == 'quality-ready' && event['encoderFallback'] != true) {
          _video.remove('encoderFallback');
          _video.remove('encoderFallbackReason');
        }
        _video.addAll(encoderMeta);
        _record(event['kind'] as String, {
          ..._numbers(event, const [
            'width',
            'height',
            'limitWidth',
            'limitHeight',
            'fps',
            'bitrate',
            'target',
          ]),
          ...encoderMeta,
        });
      case 'codec-applied' || 'codec-options' || 'color-track':
        final codec = _enums(event, const {'codec': _codecs});
        _video.addAll(codec);
        _record(event['kind'] as String, codec);
      case 'route-commit-done' || 'display-confirmed' || 'video-error':
        _record(event['kind'] as String);
    }
  }

  void _route(
    Map<String, Object?> event,
    Duration now,
    double fps,
    bool adjusting,
  ) {
    if (!_hasVideo || _recovering || _mainVideoPaused) return;
    final host = _fresh(now, _lastHost) ? _host : null;
    if (adjusting || host?['changingVideo'] == true || now < _settleUntil) {
      _lastRoute = null;
      _baseline.clear();
      _largeGaps.clear();
      _candidate = null;
      _badSince = null;
      _healthySince = null;
      return;
    }
    _lastRoute = now;
    final rtt = _number(event['rtt']);
    final encoderTarget = host?['targetConfirmed'] == true
        ? _number(host?['encoderTargetBps'])
        : null;
    final window = (fps: fps, rtt: rtt, targetBps: encoderTarget);
    StreamStallReason? reason;
    double bandwidthRecoveryBps = 0;
    if (_baseline.length >= 3) {
      final target = _median(_baseline.map((sample) => sample.targetBps));
      final normalFps = _median(_baseline.map((sample) => sample.fps));
      final normalRtt = _median(_baseline.map((sample) => sample.rtt));
      final sent = _number(host?['pacedVideoBps']) ??
          _number(host?['sentVideoBps']) ?? 0;
      final received = (_number(event['videoKbps']) ?? 0) * 1000;
      final queue = _number(host?['pacerQueueBytes']) ?? 0;
      final pacer = _number(host?['pacerBps']) ?? 0;
      // A static screen can legitimately stop producing frames. Require
      // corroborating network or sender evidence for an ingress stall.
      final pressure =
          (_number(event['loss']) ?? 0) >= 5 ||
          (rtt != null && rtt >= 120 && rtt >= normalRtt * 2 + 40) ||
          (sent >= 500_000 && received < sent / 3) ||
          host?['capturePaused'] == true ||
          (pacer > 0 && queue * 8 > pacer * 0.15);
      final lowTarget = math.min(2_500_000.0, target * 0.4);
      // A quiet desktop can legitimately send one keepalive per second.
      // Native capture counts fresh images, before encoder/pacer drops.
      final capture = _number(host?['captureFps']);
      final produced = _number(host?['encodeFps']) ?? _number(host?['sentFps']);
      final sentFps = _number(host?['sentFps']);
      final active = (capture ?? produced ?? 0) >= 8;
      final idle = capture != null && capture <= 2 && (produced ?? 0) <= 2;
      final freshOutput = _fresh(now, _lastOutput);
      if (sentFps != null && sentFps >= 8 && freshOutput && _outputFps != null) {
        _deliveryRatios.add(math.min(fps, _outputFps!) / sentFps);
        if (_deliveryRatios.length > 3) _deliveryRatios.removeFirst();
      } else {
        _deliveryRatios.clear();
      }
      // Older hosts omit largestSendGapMs. When output closely matches sentFps
      // with low receive-to-decode latency and zero network/pacer pressure across
      // recent windows, periodic ~500 ms gaps are source-paced desktop pauses.
      final hostPacedQuiet =
          _hostSendGaps.isEmpty &&
          !pressure &&
          _deliveryRatios.length >= 2 &&
          _deliveryRatios.every((r) => r >= 0.75) &&
          (_receiveIntervalMs == null || _receiveIntervalMs! < 80);
      while (_largeGaps.isNotEmpty &&
          now - _largeGaps.first > const Duration(seconds: 4)) {
        _largeGaps.removeFirst();
      }
      final gaps = active && freshOutput && _largeGaps.length >= 2 && !hostPacedQuiet;
      final starved = fps <= math.max(2, normalFps * 0.25) ||
          (freshOutput && (_outputFps ?? fps) <= 2);
      final degraded = gaps || (starved && (active || pressure));
      if (!idle && degraded && encoderTarget != null && encoderTarget <= lowTarget) {
        reason = StreamStallReason.bandwidthDrop;
        bandwidthRecoveryBps = lowTarget * 1.2;
      } else if (!idle && (gaps ||
          (normalFps >= 8 && fps <= math.max(2, normalFps * 0.2) &&
              (pressure || active)))) {
        reason = StreamStallReason.slowVideo;
      } else if (fps >= 12 &&
          _fresh(now, _lastOutput) &&
          _outputFps != null &&
          _outputFps! <= 2) {
        reason = StreamStallReason.decoderOutput;
      }
    }
    if (reason != null) {
      _degraded(reason, now, bandwidthRecoveryBps);
    } else {
      _candidate = null;
      _badSince = null;
      _baseline.add(window);
      if (_baseline.length > 12) _baseline.removeFirst();
      final incident = _incident;
      if (incident == null || incident.recovered != null) return;
      final healthy = switch (incident.reason) {
        StreamStallReason.bandwidthDrop =>
          encoderTarget != null &&
              encoderTarget >= incident.bandwidthRecoveryBps,
        StreamStallReason.decoderOutput =>
          _fresh(now, _lastOutput) && (_outputFps ?? 0) > 2,
        StreamStallReason.slowVideo ||
        StreamStallReason.connectionInterrupted => fps >= 8,
        StreamStallReason.telemetryGap => true,
      };
      if (!healthy) {
        _healthySince = null;
        return;
      }
      _healthySince ??= now;
      if (now - _healthySince! >= _confirm) {
        incident.recovered = now;
        AppLogger.log('stall_recovered');
        _record('recovered');
      }
    }
  }

  static bool _fresh(Duration now, Duration? when) =>
      when != null && now - when <= const Duration(seconds: 3);

  static double _median(Iterable<double?> values) {
    final sorted = values.whereType<double>().toList()..sort();
    return sorted.isEmpty ? 0 : sorted[sorted.length ~/ 2];
  }

  void _degraded(
    StreamStallReason reason,
    Duration now,
    double bandwidthRecoveryBps,
  ) {
    _healthySince = null;
    if (_candidate != reason) {
      _candidate = reason;
      _badSince = now;
    }
    if (now - _badSince! >= _confirm) {
      _trigger(reason, now, bandwidthRecoveryBps: bandwidthRecoveryBps);
    }
  }

  void _trigger(
    StreamStallReason reason,
    Duration now, {
    double bandwidthRecoveryBps = 0,
  }) {
    final last = _incident;
    if (last != null &&
        (!last.dismissed ||
            last.recovered == null ||
            now - last.detected < const Duration(minutes: 2))) {
      return;
    }
    _prune(now);
    AppLogger.log('stall_triggered');
    AppLogger.stall = _snapshot;
    _incident = _StreamIncident(
      reason,
      now,
      DateTime.now().toUtc(),
      _recent.toList(),
      bandwidthRecoveryBps,
      Map.of(_video),
    );
    _showNotice = false;
  }

  /// Advances time-based checks even when the video pipeline emits no events.
  void check() {
    final now = _elapsed();
    if (!_isForeground() || _recovering || _mainVideoPaused) return;
    if (_hasVideo) {
      if (_lastRoute case final since?
          when now - since >= _telemetryTimeout) {
        _healthySince = null;
        _trigger(StreamStallReason.telemetryGap, now);
      }
    }
    _notifyIfReady(now);
  }

  void _notifyIfReady(Duration now, {bool finished = false}) {
    final incident = _incident;
    if (incident == null ||
        _showNotice ||
        incident.dismissed ||
        (!finished && now - incident.detected < _tailBeforeNotice)) {
      return;
    }
    _showNotice = true;
    notifyListeners();
  }

  String? _snapshot() => report(viewerPlatform: defaultTargetPlatform.name);

  void dismiss() {
    _incident?.dismissed = true;
    notifyListeners();
  }

  static double? _number(Object? value) =>
      value is num && value.isFinite && value >= 0 ? value.toDouble() : null;

  static Map<String, Object> _numbers(Map data, List<String> keys) => {
    for (final key in keys)
      if (data[key] case final num value when _number(value) != null)
        key: value,
  };

  static Map<String, Object> _enums(
    Map data,
    Map<String, Set<String>> allowed,
  ) => {
    for (final MapEntry(:key, :value) in allowed.entries)
      if (data[key] case final String text when value.contains(text)) key: text,
  };

  static Map<String, Object> _encoderTelemetry(Map data) => {
    if (data['encoder'] case final String text
        when _encoderText.hasMatch(text))
      'encoder': text,
    ..._enums(data, const {'encoderBackend': _encoderBackends}),
    if (data['encoderFallback'] case final bool fb when fb)
      'encoderFallback': true,
    if (data['encoderFallbackReason'] case final String reason
        when _fallbackReasonText.hasMatch(reason))
      'encoderFallbackReason': reason,
    if (data['gpuName'] case final String gpu when _gpuNameText.hasMatch(gpu))
      'gpuName': gpu,
    if (data['gpuDriverVersion'] case final String drv
        when _driverVersionText.hasMatch(drv))
      'gpuDriverVersion': drv,
  };

  static Map<String, Object> _gpuFromHostEnv(Map env) => {
    if (env['gpuName'] case final String gpu when _gpuNameText.hasMatch(gpu))
      'gpuName': gpu,
    if (env['gpuDriverVersion'] case final String drv
        when _driverVersionText.hasMatch(drv))
      'gpuDriverVersion': drv,
  };

  void _prune(Duration now) {
    final oldest = (now - _history).inMilliseconds;
    while (_recent.isNotEmpty && (_recent.first['atMs'] as int) < oldest) {
      _recent.removeFirst();
    }
  }

  void _record(String kind, [Map<String, Object> fields = const {}]) {
    final now = _elapsed();
    final record = {'atMs': now.inMilliseconds, 'type': kind, ...fields};
    _prune(now);
    if (_recent.length == _sampleLimit) _recent.removeFirst();
    _recent.add(record);
    if (_incident case final incident?
        when now - incident.detected <= _initialTail &&
            incident.firstAfter.length < _sampleLimit) {
      incident.firstAfter.add(record);
    }
  }

  String? report({
    required String viewerPlatform,
    String? hostPlatform,
    String? appVersion,
  }) {
    final incident = _incident;
    if (incident == null) return null;
    final now = _elapsed();
    _prune(now);
    return const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'uiFrameSummary': AppLogger.frames.summary(),
      'type': 'openremote-stream-stall',
      'connectionTimeline': connectionTimeline,
      'viewerPlatform': viewerPlatform,
      if (incident.video.isNotEmpty) 'video': incident.video,
      if (hostPlatform == 'macos' ||
          hostPlatform == 'windows' ||
          hostPlatform == 'linux')
        'hostPlatform': hostPlatform,
      'appVersion': ?appVersion,
      'reason': incident.reason.name,
      'detectedUtc': incident.detectedUtc.toIso8601String(),
      'detectedAtMs': incident.detected.inMilliseconds,
      'recoveredAtMs': ?incident.recovered?.inMilliseconds,
      'exportedAtMs': now.inMilliseconds,
      'samples': [
        ...incident.lead,
        ...incident.firstAfter,
        for (final record in _recent)
          if ((record['atMs'] as int) >
              (incident.detected + _initialTail).inMilliseconds)
            record,
      ],
    });
  }

  void _finishViewer() => _summary?.finish(_elapsed(), 'local_close');

  @override
  void dispose() {
    _finishViewer();
    if (AppLogger.finishViewer == _finishViewer) AppLogger.finishViewer = null;
    if (AppLogger.stall == _snapshot) AppLogger.stall = null;
    _timer?.cancel();
    super.dispose();
  }
}
