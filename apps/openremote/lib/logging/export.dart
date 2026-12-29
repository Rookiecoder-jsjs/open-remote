// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:openremote_native/diagnostic_io.dart';

import 'stages.dart';
import 'session_data.dart';
import 'update_events.dart';

const _roles = {
  'viewer',
  'host',
  'agent',
  'worker',
  'mobile',
  'terminal-client',
  'terminal-host',
  'files-client',
  'files-host',
  'session',
  'service',
};
const _events = {
  ...diagnosticEvents,
  ...updateEvents,
  'terminal-remote-set',
  'terminal-answer-created',
  'terminal-gather-done',
  'terminal-gather-timeout',
  'terminal-stall',
  'files-accepted',
  'files-offer-received',
  'files-remote-set',
  'files-answer-created',
  'files-gather-done',
  'files-gather-timeout',
  'files-answer-sent',
  'files-connected',
  'files-failed',
  'files-stall',
  'helper_stopped',
  'setting_change',
  'terminal-dial',
  'terminal-join-sent',
  'terminal-waiting',
  'terminal-request',
  'terminal-approved',
  'terminal-denied',
  'terminal-accepted',
  'terminal-offer-sent',
  'terminal-offer-received',
  'terminal-answer-sent',
  'terminal-answer-received',
  'terminal-ice-checking',
  'terminal-ice-connected',
  'terminal-ice-failed',
  'terminal-ice-disconnected',
  'terminal-channel-open',
  'terminal-setup-failed',
  ...connectionStages,
  'start',
  'ended',
  'error',
  'panic',
  'connected',
  'recovering',
  'codec-error',
  'display-error',
  'bitrate-error',
  'video-size',
  'end-session',
  'file-error',
  'display-mode-set',
  'prepare-video',
  'viewer_start',
  'video_size',
  'first_decoder_output',
  'route_direct',
  'route_relay',
  'rejoin_requested',
  'error_page',
  'jank_burst',
  'main_thread_stall',
  'main_thread_recovered',
  'stall_triggered',
  'stall_recovered',
  'helper_exit',
  'helper_crashed',
  'inactive',
  'paused',
  'hidden',
  'detached',
  'resumed',
  'launch',
};
// Remote-session settings the user changed (no device names or addresses).
const _settings = {'display', 'bitrate', 'codec', 'static-refine', 'stream-limit', 'smooth'};
bool _stage(Object? value) =>
    value is String &&
    (_events.contains(value) ||
        (value.startsWith('backup_') &&
            dialStages.contains(value.substring(7))) ||
        RegExp(r'^pair_(host|srflx|prflx|relay)_(host|srflx|prflx|relay)$')
            .hasMatch(value));

String? _row(String line) {
  if (line.length > 512) return null;
  final dynamic row;
  try {
    row = jsonDecode(line);
  } on FormatException {
    return null;
  }
  if (row is! Map ||
      !_stage(row['ev']) ||
      row['kv'] is! Map ||
      row['ts'] is! String ||
      DateTime.tryParse(row['ts']) == null) {
    return null;
  }
  final kv = row['kv'] as Map;
  final safe = jsonEncode({
    'ts': DateTime.parse(row['ts']).toUtc().toIso8601String(),
    for (final k in ['pid', 'monoMs'])
      if (row[k] is int) k: row[k],
    'sid': RegExp(r'^s_[0-9a-f]{8,16}$').stringMatch('${row['sid']}') ?? '-',
    if (const {
          'flutter',
          'native-mac',
          'native-ios',
          'native-win',
          'native-linux',
          'native-android',
        }.contains(row['proc']) ||
        _roles.any((r) => row['proc'] == 'go-$r'))
      'proc': row['proc'],
    if (const {
      'app',
      'ui',
      'helper',
      'watchdog',
      'system',
    }.contains(row['mod']))
      'mod': row['mod'],
    if (const {'INFO', 'WARN', 'ERROR', 'FATAL'}.contains(row['lvl']))
      'lvl': row['lvl'],
    'ev': row['ev'],
    'kv': {
      if (diagnosticEvents.contains(row['ev'])) ...safeFields(kv),
      if (updateEvents.contains(row['ev'])) ...safeUpdateFields(kv),
      for (final k in [
        'attempt',
        'coreMs',
        'count',
        'maxBuildMs',
        'maxRasterMs',
        'maxTotalMs',
        'blockedMs',
        'dropped',
        'exitCode',
        'stderrTailLines',
      ])
        if (kv[k] is int) k: kv[k],
      if (_stage(kv['phase'])) 'phase': kv['phase'],
      if (const {'main', 'session'}.contains(kv['window']))
        'window': kv['window'],
      if (_roles.contains(kv['role'])) 'role': kv['role'],
      if (row['ev'] == 'setting_change' && _settings.contains(kv['setting']))
        'setting': kv['setting'],
      if (row['ev'] == 'setting_change') ...{
        for (final k in ['value', 'width', 'height', 'refreshMilliHz', 'systemScale', 'scale'])
          if (kv[k] is int) k: kv[k],
        if (kv['setting'] == 'codec' && codecSettings.contains(kv['codec']))
          'codec': kv['codec'],
      },
    },
  });
  return safe.length <= 512 ? safe : null;
}

// Raw panic values, command lines, filenames and error messages stay local.
// Only source line numbers and known runtime markers cross this boundary.
String? _stack(String line) {
  if (line.length > 2048) return null;
  if (line.startsWith('panic:')) return 'panic';
  if (line.startsWith('fatal error:')) return 'fatal error';
  final goroutine = RegExp(r'^goroutine \d+ \[[a-zA-Z0-9 ,.]{1,64}\]:$');
  if (goroutine.hasMatch(line)) return line;
  if (line.startsWith('goroutine ')) return 'goroutine';
  final stall = RegExp(r'^\[stall [a-z-]{1,32} role=[a-z-]{1,20} at=[0-9TZ:.-]{1,40}\]$');
  if (stall.hasMatch(line)) return line;
  // Function names from Go, our own packages and open-source dependencies
  // are code locations, not user data. Arguments are dropped.
  final function = RegExp(
    r'^((?:github\.com/(?:pion|pepedd864/open-remote|coder)/|golang\.org/x/|runtime\.|net\.|net/|sync\.|internal/|context\.|os\.|syscall\.|crypto/|time\.|main\.)[A-Za-z0-9_./()*\[\]-]{1,200})\(',
  ).firstMatch(line);
  if (function != null) return function[1];
  final exit = RegExp(r'^\[exit pid=\d+ status=-?\d+ reason=\d+\]$');
  if (exit.hasMatch(line)) return line;
  final frame = RegExp(r'^\s*(?:.*[/\\])?([a-zA-Z_0-9]+)\.go:(\d{1,6})')
      .firstMatch(line);
  final known = RegExp(
    r'[/\\](?:pion|open-remote[^/\\]*|go|libexec)[/\\]',
  ).hasMatch(line);
  if (frame != null) {
    final file =
        const {
          'main',
          'viewer',
          'agent',
          'session',
          'runtime',
          'panic',
          'proc',
          'map',
          'server',
          'event_gate',
        }.contains(frame[1]) || known
        ? frame[1]
        : 'source';
    return '$file.go:${frame[2]}';
  }
  if (RegExp(r'^(app|system|runtime|native)\+0x[0-9a-f]{1,12}$')
      .hasMatch(line)) {
    return line;
  }
  return null;
}

typedef Bundle = ({Uint8List bytes, List<String> names});

Bundle buildBundle(
  String? path,
  Map<String, Object> metadata,
  String? snapshot,
) {
  final archive = Archive();
  final names = <String>[];
  void add(String name, List<int> bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
    names.add(name);
  }

  final cutoff = DateTime.now().subtract(const Duration(days: 7));
  final logDir = path == null || path.isEmpty ? null : Directory(path);
  final files =
      logDir != null && logDir.existsSync()
          ? (logFiles(logDir)
                .map((f) => (f, f.statSync()))
                .where((e) => e.$2.modified.isAfter(cutoff))
                .toList()
              ..sort((a, b) => b.$2.modified.compareTo(a.$2.modified)))
          : <(File, FileStat)>[];
  int remaining = 8 * mib, truncated = 0, discarded = 0;
  final drops = <String, int>{};
  for (final (file, stat) in files) {
    if (remaining <= 0 || names.length >= 256) {
      truncated++;
      continue;
    }
    final name = file.uri.pathSegments.last;
    try {
      final input = file.openSync();
      final Uint8List data;
      try {
        if (stat.size > 4 * mib) {
          input.setPositionSync(stat.size - 4 * mib);
          truncated++;
        }
        data = input.readSync(4 * mib);
      } finally {
        input.closeSync();
      }
      final structured = name.endsWith('.jsonl');
      final lines = const LineSplitter().convert(
        utf8.decode(data, allowMalformed: true),
      );
      final output = <String>[];
      for (final line in lines.reversed) {
        final safe = structured ? _row(line) : _stack(line);
        if (safe == null) {
          discarded++;
          continue;
        }
        if (safe.length + 1 > remaining) {
          truncated++;
          break;
        }
        if (structured && safe.contains('"dropped"')) {
          final count = jsonDecode(safe)['kv']['dropped'] as int;
          drops[name] = (drops[name] ?? 0) + count;
        }
        remaining -= safe.length + 1;
        output.add(safe);
      }
      if (output.isNotEmpty) {
        add(name, utf8.encode('${output.reversed.join("\n")}\n'));
      }
    } on FileSystemException {
      truncated++;
    }
  }
  if (snapshot != null) {
    // StreamStallMonitor already restricts fields. Drop arbitrary strings
    // (including hardware descriptions) again at the archive boundary.
    final isoUtc = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$');
    const stallTokens = {
      'slowVideo',
      'decoderOutput',
      'bandwidthDrop',
      'connectionInterrupted',
      'telemetryGap',
      'direct',
      'relay',
      'openremote-stream-stall',
      'macOS',
      'windows',
      'android',
      'iOS',
      'linux',
      'session',
      'main',
      'viewerStarted',
      'videoSize',
      'hostRate',
      'receive',
      'localVideo',
      'hostVideo',
      'capture-state',
      'quality-ready',
      'video-applied',
      'quality-applied',
      'codec-applied',
      'codec-options',
      'color-track',
      'route-commit-done',
      'display-confirmed',
      'video-error',
      'settingsChanging',
      'foreground',
      'background',
      'recovered',
      'h264',
      'h265',
      'av1',
      'h265-hdr',
      'h265-444',
      'rgb',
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
      'normal',
      'overuse',
      'underuse',
      'wifi',
      'cellular',
      'ethernet',
      'unknown',
      'udp',
      'tcp',
      'tls',
      'host',
      'srflx',
      'prflx',
      'sck',
      'dxgi',
      'wgc',
      's',
      'd',
      'c',
      'surface',
      'callback',
    };
    final value = jsonDecode(
      snapshot,
      reviver: (key, value) {
        if (value is! String ||
            _stage(value) ||
            stallTokens.contains(value) ||
            (key == 'detectedUtc' && isoUtc.hasMatch(value))) {
          return value;
        }
        return null;
      },
    );
    final data = utf8.encode(jsonEncode(value));
    if (data.length <= 512 * 1024) {
      add('stall.json', data);
    } else {
      truncated++;
    }
  }
  add(
    'manifest.json',
    utf8.encode(
      jsonEncode({
        ...metadata,
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'dropsByFile': drops,
        'truncatedFiles': truncated,
        'discardedLines': discarded,
      }),
    ),
  );
  final bytes = Uint8List.fromList(ZipEncoder().encode(archive)!);
  if (bytes.length > 10 * mib) throw StateError('Archive too large');
  return (bytes: bytes, names: names);
}
