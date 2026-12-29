// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:io';

typedef Emit = void Function(String event, Map<String, Object> fields);

const codecs = {
  'h264',
  'h265',
  'h265-hdr',
  'h265-444',
  'av1',
  'rgb',
  'unknown',
};
const codecSettings = {...codecs, 'auto', 'normal'};
const backends = {
  'nvenc-sdk',
  'amf',
  'ffmpeg-amf',
  'ffmpeg-nvenc',
  'ffmpeg-qsv',
  'mft',
  'software',
  'videotoolbox',
  'mediacodec',
  'vaapi',
  'd3d11',
  'hardware',
  'unknown',
};
const candidates = {'host', 'srflx', 'prflx', 'relay', 'unknown'};
const permissions = {
  'granted',
  'denied',
  'pending',
  'unknown',
  'na',
  'restricted',
  'prompt',
};
const sessionEnums = <String, Set<String>>{
  'role': {'host', 'viewer'},
  'codec': codecs,
  'encoder': backends,
  'decoder': backends,
  'local': candidates,
  'remote': candidates,
  'proto': {'tcp', 'udp', 'unknown'},
  'turn': {'udp', 'tcp', 'tls'},
  'family': {'v4', 'v6', 'unknown'},
  'why': {
    'local_close',
    'remote_close',
    'signal_lost',
    'worker_exit',
    'error',
    'timeout',
    'cancelled',
    'setup_failed',
    'initial',
    'pair_change',
    'ice_restart',
    'peer_switch',
    'network_change',
    'rebuild',
    'deadline',
    'no_renderer',
    'drawable_miss',
    'command_error',
    'watchdog',
    'surface_error',
    'render_error',
    'device_lost',
    'window_unavailable',
    'applied',
    'adapted',
    'hz_jump',
    'unknown',
  },
  'side': {'local', 'peer'},
  'os': {'macos', 'windows', 'linux', 'android', 'ios', 'unknown'},
  'screen': permissions,
  'input': permissions,
  'mic': permissions,
  'state': {
    'screen_off',
    'screen_on',
    'offline',
    'online',
    'changed',
    'wifi',
    'sleep',
    'wake',
    'low',
    'normal',
    'thermal',
    'plug',
    'unplug',
    'created',
    'removed',
    'mode',
    'initial',
    'restart',
    'failed',
    'started',
    'denied',
    'background',
    'foreground',
    'ready',
    'detached',
    'fallback',
  },
  'source': {'sck', 'wgc', 'dxgi', 'gdi'},
};
const sessionNumbers = {
  'durationMs',
  'fps100',
  'output100',
  'render100',
  'renderMaxGapMs',
  'displayHz',
  'liveHz',
  'requestedHz',
  'targetFps',
  'native',
  'out50m100',
  'out100m100',
  'send50m100',
  'send100m100',
  'kbps',
  'lossBp',
  'rtt50',
  'rtt95',
  'w',
  'h',
  'atMs',
  'code',
  'fallbackMs',
  'refreshMilliHz',
  'screens',
  'virtual',
  'level',
  'build',
  'appMajor',
  'appMinor',
  'appPatch',
  'osMajor',
  'osMinor',
  'osPatch',
  'osBuild',
};
const diagnosticEvents = {
  'session_summary',
  'render_rate',
  'native_display',
  'video_change',
  'refresh_rate',
  'route_change',
  'versions',
  'permissions',
  'capture_change',
  'display_change',
  'network_change',
  'power_change',
};
Map<String, Object> safeFields(Map data) => {
  for (final key in sessionNumbers)
    if (data[key] case final int v when v >= -2147483648 && v <= 4294967295)
      key: v,
  for (final entry in sessionEnums.entries)
    if (entry.value.contains(data[entry.key]))
      entry.key: data[entry.key] as String,
};

// Parse bounded components only. A fourth dotted component is not a version
// here: neither IP literals nor arbitrary vendor strings are copied through.
Map<String, Object> versionFields(
  Object? platform,
  Object? app,
  Object? build,
  Object? os,
) {
  final name = platform is String ? platform.toLowerCase() : 'unknown';
  final result = <String, Object>{
    'os': sessionEnums['os']!.contains(name) ? name : 'unknown',
  };
  final a = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,4})(?:\+(\d{1,5}))?$')
      .firstMatch(app is String ? app : '');
  // Never parse opaque build labels or the numerals inside a token.
  final o = RegExp(
    r'^(?:(?:macOS|iOS|Android|Windows|Linux|Ubuntu|Debian|Fedora|Mint) +)?(?:Version +)?(\d{1,3})(?:\.(\d{1,3})(?:\.(\d{1,5}))?)?(?= |$|-)',
    caseSensitive: false,
  ).firstMatch(os is String ? os : '');
  for (final (prefix, match) in [('app', a), ('os', o)]) {
    if (match == null) continue;
    for (final (i, key) in ['Major', 'Minor', 'Patch'].indexed) {
      if (match[i + 1] != null) {
        result['$prefix$key'] = int.parse(match[i + 1]!);
      }
    }
  }
  final b = a?[4] ?? build;
  if (b is String && RegExp(r'^\d{1,5}$').hasMatch(b)) {
    result['build'] = int.parse(b);
  }
  if (name == 'windows' && os is String && o != null) {
    final build = RegExp(
      r'\((?:build )?(\d{4,5})(?:\.\d{1,5})?\)$',
      caseSensitive: false,
    ).firstMatch(os);
    if (build != null) result['osBuild'] = int.parse(build[1]!);
  }
  return result;
}

String implementation(Object? value) {
  if (value is! String) return 'unknown';
  final name = value.toLowerCase();
  if (backends.contains(name)) return name;
  if (name.contains('cpu') || name.contains('software')) return 'software';
  for (final key in [
    'videotoolbox',
    'mediacodec',
    'd3d11',
    'vaapi',
    'amf',
    'mft',
  ]) {
    if (name.contains(key)) return key;
  }
  return name.contains('gpu') ? 'hardware' : 'unknown';
}

class _Mean {
  double sum = 0;
  int n = 0;
  void add(Object? value) {
    if (value is num && value.isFinite && value >= 0 && value < 100000000) {
      sum += value;
      n++;
    }
  }

  int scaled(int scale) => (sum * scale / n).round();
}

class ViewerSummary {
  ViewerSummary(this.emit, this.start);
  final Emit emit;
  final Duration start;
  final _fps = _Mean(),
      _output = _Mean(),
      _render = _Mean(),
      _displayHz = _Mean(),
      _liveHz = _Mean(),
      _kbps = _Mean(),
      _loss = _Mean();
  final _rtt = <int, int>{};
  final _media = <String, Object>{};
  int? _over50, _over100;
  Duration? _lastRenderLogAt;
  double? _windowMaxRenderGapMs;
  final _windowOutput = _Mean(),
      _windowRender = _Mean(),
      _windowHz = _Mean(),
      _windowLiveHz = _Mean();
  bool ended = false;
  String? _why;
  Object? _route, _displays, _version;
  int? _virtual, _screens;
  bool? _nativeActive;
  String? _lastNativeState;
  String? _lastNativeWhy;
  double? _lastLoggedDisplayHz;
  double? _lastLoggedLiveHz;
  (int?, int?, int?)? _lastVideoFormat;

  void rebuilding() {
    _why = "rebuild";
  }

  void _recordNativeDisplay(String state, Duration now, {Object? why}) {
    _nativeActive = state == 'ready';
    final whyStr = why == null
        ? null
        : (why is String && sessionEnums['why']!.contains(why)
              ? why
              : 'unknown');
    if (_lastNativeState == state &&
        (state != 'fallback' ||
            _lastNativeWhy == whyStr ||
            _lastNativeWhy != null)) {
      return;
    }
    _lastNativeState = state;
    _lastNativeWhy = whyStr;
    emit(
      'native_display',
      safeFields({
        'state': state,
        'atMs': (now - start).inMilliseconds,
        'why': ?whyStr,
      }),
    );
  }

  void observe(Map<String, Object?> e, Duration now) {
    if (ended) return;
    final kind = e['kind'];
    switch (kind) {
      case 'route':
        _fps.add(e['videoFps']);
        _kbps.add(e['videoKbps']);
        _loss.add(e['loss']);
        if (e['rtt'] case final int ms when ms > 0 && ms <= 60000) {
          _rtt[ms] = (_rtt[ms] ?? 0) + 1;
        }
        final local = e['localCandidateType'],
            remote = e['remoteCandidateType'];
        if (!candidates.contains(local) || !candidates.contains(remote)) return;
        final address = e['localAddress'];
        final family = address is String
            ? InternetAddress.tryParse(address)?.type
            : null;
        final fields = safeFields({
          'local': local,
          'remote': remote,
          'proto': e['routeProtocol'],
          'turn': e['localRelayProtocol'],
          'family': family == InternetAddressType.IPv4
              ? 'v4'
              : family == InternetAddressType.IPv6
              ? 'v6'
              : 'unknown',
        });
        final key = (
          local,
          remote,
          fields['proto'],
          fields['turn'],
          fields['family'],
        );
        if (key != _route || _why != null) {
          emit('route_change', {
            ...fields,
            'atMs': (now - start).inMilliseconds,
            'why': _route == null ? 'initial' : _why ?? 'pair_change',
          });
          _route = key;
          _why = null;
        }
      case 'state':
        if (e['state'] == 'recovering') _why = 'ice_restart';
      case 'startup-stage':
        if (e['stage'] == 'network_callback' ||
            e['stage'] == 'network_available') {
          _why = 'network_change';
          emit('network_change', {'state': 'changed'});
        }
      case 'native-display-ready':
        _recordNativeDisplay('ready', now);
      case 'native-display-detached':
        _recordNativeDisplay('detached', now);
      case 'native-display-unavailable':
        _recordNativeDisplay('fallback', now, why: e['why']);
      case 'refresh-rate-request':
        final req = (e['requestedHz'] as num?)?.round();
        final applied = (e['displayHz'] as num?)?.round();
        if (req != null && req >= 0) {
          emit(
            'refresh_rate',
            safeFields({
              'atMs': (now - start).inMilliseconds,
              'requestedHz': req,
              if (applied != null && applied > 0) 'displayHz': applied,
            }),
          );
        }
      case 'linux-render-rate' || 'local-frame-stats':
        final outFps = e['outputFps'] ?? e['textureFps'];
        final renFps = e['renderFps'];
        final hz = e['displayHz'];
        final liveHz = e['liveDisplayHz'];
        final hzNum = hz is num && hz.isFinite && hz > 0 ? hz.toDouble() : null;
        final liveHzNum = liveHz is num && liveHz.isFinite && liveHz > 0
            ? liveHz.toDouble()
            : null;
        final hzJump =
            (hzNum != null &&
                _lastLoggedDisplayHz != null &&
                (hzNum - _lastLoggedDisplayHz!).abs() >= 10) ||
            (liveHzNum != null &&
                _lastLoggedLiveHz != null &&
                (liveHzNum - _lastLoggedLiveHz!).abs() >= 10);
        if (e['nativeActive'] case final bool active) {
          _nativeActive = active;
        }
        _output.add(outFps);
        _render.add(renFps);
        _displayHz.add(hz);
        _liveHz.add(liveHz);
        _windowOutput.add(outFps);
        _windowRender.add(renFps);
        _windowHz.add(hz);
        _windowLiveHz.add(liveHz);
        if (e['renderMaxGapMs'] case final num gap
            when gap.isFinite && gap >= 0) {
          final g = gap.toDouble();
          _windowMaxRenderGapMs = _windowMaxRenderGapMs == null
              ? g
              : (g > _windowMaxRenderGapMs! ? g : _windowMaxRenderGapMs);
        }
        if (renFps != null ||
            hzJump ||
            (outFps != null && e['nativeActive'] is bool)) {
          final last = _lastRenderLogAt;
          if (hzJump ||
              last == null ||
              now - last >= const Duration(seconds: 10)) {
            _lastRenderLogAt = now;
            final loggedHz = hzJump && hzNum != null
                ? hzNum.round()
                : (_windowHz.n > 0 ? _windowHz.scaled(1) : null);
            final loggedLiveHz = hzJump && liveHzNum != null
                ? liveHzNum.round()
                : (_windowLiveHz.n > 0 ? _windowLiveHz.scaled(1) : null);
            if (loggedHz != null) _lastLoggedDisplayHz = loggedHz.toDouble();
            if (loggedLiveHz != null) {
              _lastLoggedLiveHz = loggedLiveHz.toDouble();
            }
            emit(
              'render_rate',
              safeFields({
                'atMs': (now - start).inMilliseconds,
                if (hzJump) 'why': 'hz_jump',
                if (_windowOutput.n > 0) 'output100': _windowOutput.scaled(100),
                if (_windowRender.n > 0) 'render100': _windowRender.scaled(100),
                if (_windowMaxRenderGapMs != null)
                  'renderMaxGapMs': _windowMaxRenderGapMs!.round(),
                'displayHz': ?loggedHz,
                'liveHz': ?loggedLiveHz,
                if (_nativeActive != null) 'native': _nativeActive! ? 1 : 0,
              }),
            );
            _windowOutput.sum = 0;
            _windowOutput.n = 0;
            _windowRender.sum = 0;
            _windowRender.n = 0;
            _windowHz.sum = 0;
            _windowHz.n = 0;
            _windowLiveHz.sum = 0;
            _windowLiveHz.n = 0;
            _windowMaxRenderGapMs = null;
          }
        }
        if (e['outputGapsOver50Ms'] case final int n when n >= 0) {
          _over50 = (_over50 ?? 0) + n;
        }
        if (e['outputGapsOver100Ms'] case final int n when n >= 0) {
          _over100 = (_over100 ?? 0) + n;
        }
      case 'display-list' || 'display-confirmed':
        if (e['displays'] case final List rows) {
          final virtual = rows
              .whereType<Map>()
              .where((d) => d['virtual'] == true)
              .length;
          final active =
              rows
                  .whereType<Map>()
                  .where((d) => d['id'] == e['current'])
                  .firstOrNull ??
              rows.whereType<Map>().firstOrNull;
          final fields = safeFields({
            'screens': rows.length,
            'virtual': virtual,
            'w': active?['pixelWidth'] ?? active?['width'],
            'h': active?['pixelHeight'] ?? active?['height'],
            'refreshMilliHz':
                active?['actualRefreshMilliHz'] ?? active?['refreshMilliHz'],
          });
          final key = (
            rows.length,
            virtual,
            fields['w'],
            fields['h'],
            fields['refreshMilliHz'],
          );
          if (key != _displays) {
            final state = _virtual == null
                ? 'initial'
                : virtual > _virtual!
                ? 'created'
                : virtual < _virtual!
                ? 'removed'
                : rows.length > _screens!
                ? 'plug'
                : rows.length < _screens!
                ? 'unplug'
                : 'mode';
            emit('display_change', {...fields, 'state': state});
            _displays = key;
            _screens = rows.length;
            _virtual = virtual;
          }
        }
      case 'decoder':
        _media['decoder'] = implementation(e['decoder']);
      case 'stream-health' ||
          'video-size' ||
          'quality-ready' ||
          'quality-applied' ||
          'video-applied' ||
          'video-adapted' ||
          'codec-applied' ||
          'capture-state' ||
          'frame-stats' ||
          'accepted':
        final m = e['streamHealth'] is Map ? e['streamHealth'] as Map : e;
        if (m['width'] case final int w when w > 0 && w <= 65535) {
          _media['w'] = w;
        }
        if (m['height'] case final int h when h > 0 && h <= 65535) {
          _media['h'] = h;
        }
        if (e['kind'] == 'quality-ready' ||
            e['kind'] == 'video-applied' ||
            e['kind'] == 'video-adapted') {
          final w = e['width'] is num && (e['width'] as num) > 0
              ? (e['width'] as num).round()
              : null;
          final h = e['height'] is num && (e['height'] as num) > 0
              ? (e['height'] as num).round()
              : null;
          final targetFps = e['fps'] is num && (e['fps'] as num) > 0
              ? (e['fps'] as num).round()
              : null;
          final nextFormat = (w, h, targetFps);
          if ((w != null || h != null || targetFps != null) &&
              (e['kind'] == 'video-adapted' || nextFormat != _lastVideoFormat)) {
            _lastVideoFormat = nextFormat;
            emit(
              'video_change',
              safeFields({
                'atMs': (now - start).inMilliseconds,
                'why': switch (e['kind']) {
                  'video-adapted' => 'adapted',
                  'quality-ready' => 'initial',
                  _ => 'applied',
                },
                'w': ?w,
                'h': ?h,
                'targetFps': ?targetFps,
              }),
            );
          }
        }
        if (codecs.contains(m['codec'])) _media['codec'] = m['codec'] as String;
        final encoder = implementation(m['encoderBackend'] ?? m['encoder']);
        if (encoder != 'unknown') _media['encoder'] = encoder;
        if (e['hostEnv'] case final Map env) {
          final fields = versionFields(
            env['os'],
            env['appVersion'],
            null,
            env['osVersion'],
          );
          final key = fields.toString();
          if (_version != key) {
            emit('versions', {'side': 'peer', 'role': 'host', ...fields});
            _version = key;
          }
        }
      case 'error' || 'ended':
        if (e['errorCode'] == 'session_rejoin') {
          _why = 'ice_restart';
          return;
        }
        finish(now, kind == 'error' ? 'error' : 'remote_close');
    }
  }

  void finish(Duration now, String reason) {
    if (ended) return;
    ended = true;
    final ms = (now - start).inMilliseconds.clamp(1, 4294967295);
    final sorted = _rtt.keys.toList()..sort();
    final total = _rtt.values.fold<int>(0, (a, b) => a + b);
    int percentile(int pct) {
      var n = 0;
      for (final k in sorted) {
        n += _rtt[k]!;
        if (n * 100 >= pct * total) return k;
      }
      return 0;
    }

    emit(
      'session_summary',
      safeFields({
        'role': 'viewer',
        'durationMs': ms,
        'why': reason,
        ..._media,
        if (_fps.n > 0) 'fps100': _fps.scaled(100),
        if (_output.n > 0) 'output100': _output.scaled(100),
        if (_render.n > 0) 'render100': _render.scaled(100),
        if (_displayHz.n > 0) 'displayHz': _displayHz.scaled(1),
        if (_liveHz.n > 0) 'liveHz': _liveHz.scaled(1),
        if (_nativeActive != null) 'native': _nativeActive! ? 1 : 0,
        if (_over50 != null) 'out50m100': (_over50! * 6000000 / ms).round(),
        if (_over100 != null) 'out100m100': (_over100! * 6000000 / ms).round(),
        if (_kbps.n > 0) 'kbps': _kbps.scaled(1),
        if (_loss.n > 0) 'lossBp': _loss.scaled(100),
        if (total > 0) 'rtt50': percentile(50),
        if (total > 0) 'rtt95': percentile(95),
      }),
    );
  }
}
