// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:collection';
import 'dart:convert';

/// A bounded measurement report for a single test connection.
class SessionDiagnostics {
  SessionDiagnostics({Stopwatch? clock})
    : _clock = clock ?? (Stopwatch()..start());

  static const enabled = bool.fromEnvironment('OPENREMOTE_SESSION_DIAGNOSTICS');
  static const _stages = {
    'signal_start',
    'dns_start',
    'dns_ready',
    'signal_ready', 'signal_reused',
    'request_sent',
    'waiting',
    'accepted',
    'gather_start',
    'gather_complete',
    'relay_candidate',
    'ice_checking',
    'first_selected_pair',
    'ice_connected',
    'dtls_start',
    'dtls_ready',
    'first_video_rtp',
    'offer_received',
    'answer_sent',
    'peer_connected',
    'first_encoded_frame_received',
  };
  static const _hostStages = {
    'approvalSentMs',
    'acceptedMs',
    'offerSentMs',
    'answerReceivedMs',
    'peerConnectedMs',
    'captureReadyMs',
    'firstEncodedMs',
    'firstSampleWrittenMs',
  };
  final Stopwatch _clock;
  final _app = <String, int>{};
  final _viewer = <String, int>{};
  final _delivered = <String, int>{};
  final _durations = <String, int>{};
  Map<String, Object>? _firstRoute;

  // The app clock starts in openRemoteSession. Keep receipt times separate
  // from native timestamps and host-relative durations, even for pooled ICE.
  Map<String, Object> startupTrace() => {
    'appMs': {..._app},
    'deliveredMs': {..._delivered},
    'coreMs': {..._viewer},
    'durationMs': {..._durations},
    'hostMs': ?_host,
    'route': ?_firstRoute,
  };
  Map<String, num>? _host;
  final _samples = ListQueue<Map<String, Object>>();
  final _uiInput = <String, int>{};

  void mark(String stage) =>
      _app.putIfAbsent(stage, () => _clock.elapsedMilliseconds);

  void inputAttempt(String kind, bool enabled) {
    if (!const {
      'move',
      'move-relative',
      'button',
      'click',
      'wheel',
      'key',
      'keyCombo',
    }.contains(kind)) {
      return;
    }
    final key = enabled ? kind : '${kind}Blocked';
    mark('firstInputAttempt');
    if (enabled) mark('firstAllowedInputAttempt');
    _uiInput.update(key, (count) => count + 1, ifAbsent: () => 1);
  }

  void requestVideoFormat() {
    mark('firstVideoFormatRequest');
    _sample('videoFormatRequested', {});
  }

  void event(Map<String, Object?> e) {
    switch (e['kind']) {
      case 'startup-stage':
        final stage = e['stage'];
        final elapsed = e['elapsedMs'];
        if (stage is String &&
            _stages.contains(stage) &&
            elapsed is int &&
            elapsed >= 0) {
          _viewer.putIfAbsent(stage, () => elapsed);
          _delivered.putIfAbsent(stage, () => _clock.elapsedMilliseconds);
        } else if ((stage == 'host_gather_duration' || stage == 'host_relay_duration') &&
            elapsed is int && elapsed >= 0 && elapsed <= 9000) {
          _durations.putIfAbsent(stage as String, () => elapsed);
        }
      case 'host-startup':
        if (e['startup'] case final Map host) {
          _host = _numbers(host, _hostStages);
        }
      case 'accepted':
        final mode = e['mode'];
        if (mode == 'control' || mode == 'view') {
          _sample('sessionMode', {'mode': mode as String});
        }
      case 'video-applied' || 'video-error':
        _sample(e['kind'] as String, {});
      case 'viewer-input-diagnostics':
        if (e['viewerInput'] case final Map input) {
          _sample('viewerInput', {
            ..._numbers(input, const {
              'received',
              'sent',
              'invalid',
              'switching',
              'channelDown',
              'backlog',
              'sendFailed',
            }),
            'appAttempts': Map<String, int>.of(_uiInput),
          });
        }
      case 'host-input-diagnostics':
        if (e['hostInput'] case final Map input) {
          _sample('hostInput', {
            ..._numbers(input, const {
              'received',
              'forwarded',
              'rejected',
              'fenced',
              'pipeError',
            }),
            if (input['switching'] case final bool switching)
              'switching': switching,
            if (input['native'] case final Map native)
              'native': {
                ..._numbers(native, const {'received', 'toInjector'}),
                if (native['injectorReady'] case final bool ready)
                  'injectorReady': ready,
              },
          });
        }
      case 'video-output-first':
        mark('firstPlatformVideoOutput');
      case 'video-surface-first':
        mark('firstSurfaceCallback');
      case 'video-size':
        mark('videoSizeReported');
      case 'state' when e['state'] == 'recovering':
        _sample('recovering', {});
      case 'route':
        _sample('route', {
          ..._numbers(e, const {'rtt', 'videoFps', 'videoKbps', 'loss'}),
          for (final key in const [
            'route',
            'routeProtocol',
            'localRelayProtocol',
            'localCandidateType',
            'remoteCandidateType',
          ])
            if (const {
              'direct',
              'relay',
              'udp',
              'tcp',
              'host',
              'srflx',
              'prflx',
            }.contains(e[key]))
              key: e[key]!,
        });
        if (e['route'] == 'direct' || e['route'] == 'relay') {
          _firstRoute ??= _samples.last;
        }
      case 'frame-stats':
        _sample(
          'frameTiming',
          _numbers(e, const {'captureMs', 'encodeMs', 'sendMs', 'assembleMs', 'senderIntervalMs'}),
        );
      case 'local-frame-stats':
        _sample(
          'phoneVideo',
          {
            ..._numbers(e, const {
              'decodeMs',
              'displayMs',
              'outputFps',
              'renderFps',
              'renderMaxGapMs',
              'displayHz',
              'liveDisplayHz',
              'largestOutputGapMs',
              'frameLatencyMs',
              'frameLatencyErrorMs',
              'receiveIntervalMs',
            }),
            if (const {'s', 'd', 'c'}.contains(e['frameLatencySource']))
              'frameLatencySource': e['frameLatencySource']!,
            if (const {'surface', 'callback'}.contains(e['frameLatencyEndpoint']))
              'frameLatencyEndpoint': e['frameLatencyEndpoint']!,
          },
        );
      case 'error' || 'ended':
        mark(e['kind'] == 'error' ? 'error' : 'ended');
    }
  }

  void _sample(String type, Map<String, Object> data) {
    if (_samples.length == 360) _samples.removeFirst();
    _samples.add({'atMs': _clock.elapsedMilliseconds, 'type': type, ...data});
  }

  Map<String, num> _numbers(Map<Object?, Object?> data, Set<String> keys) => {
    for (final key in keys)
      if (data[key] case final num value when value.isFinite && value >= 0)
        key: value,
  };

  String report({
    required String viewerPlatform,
    String? hostPlatform,
    List<Map<String, Object>> connectionTimeline = const [],
  }) =>
      const JsonEncoder.withIndent('  ').convert({
        'version': 1,
        'viewerPlatform': viewerPlatform,
        'hostPlatform': switch (hostPlatform) {
          'macos' || 'windows' || 'linux' => hostPlatform,
          _ => 'unknown',
        },
        'appMs': _app,
        if (connectionTimeline.isNotEmpty) 'connectionTimeline': connectionTimeline,
        if (_uiInput.isNotEmpty) 'appInputAttempts': _uiInput,
        'viewerCoreMsSinceConnectCommand': _viewer,
        'hostMsSinceRequestReceived': ?_host,
        'samples': _samples.toList(),
      });
}
