// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/logging/ui_jank_monitor.dart';
import 'package:openremote_app/logging/export.dart';
import 'package:openremote_app/logging/update_events.dart';
import 'package:openremote_native/diagnostic_io.dart';

void main() {
  test('codec setting export accepts only known stream preferences', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    const valid = ['auto', 'normal', 'h264', 'h265', 'av1', 'h265-444', 'h265-hdr'];
    final rows = [
      for (final value in [...valid, '123456', 'secret-token', 'file-name'])
        jsonEncode({
          'ts': '2026-01-02T00:00:00Z',
          'ev': 'setting_change',
          'kv': {'setting': 'codec', 'codec': value},
        }),
    ];
    final file = File('${dir.path}/app-10-20260102.jsonl');
    file.writeAsStringSync('${rows.join('\n')}\n');
    final zip = ZipDecoder().decodeBytes(buildBundle(dir.path, {}, null).bytes);
    final data = utf8.decode(zip.findFile('app-10-20260102.jsonl')!.content);
    final values = LineSplitter.split(data).map((s) => jsonDecode(s)['kv']['codec']);
    expect(values, [...valid, null, null, null]);
  });

  test('update events export the source by name only', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    String row(Map<String, Object> kv) => jsonEncode({
      'ts': '2026-01-02T00:00:00Z',
      'ev': 'update_source_failed',
      'kv': kv,
    });
    final file = File('${dir.path}/app-10-20260102.jsonl');
    file.writeAsStringSync(
      '${[
        row({'source': 'cnb', 'reason': 'http', 'status': 404}),
        row({'source': 'nas.example.org', 'reason': 'https://nas.example.org/a', 'code': '/home/alice', 'version': '1.2.3 alice'}),
      ].join('\n')}\n',
    );
    final zip = ZipDecoder().decodeBytes(buildBundle(dir.path, {}, null).bytes);
    final data = utf8.decode(zip.findFile('app-10-20260102.jsonl')!.content);
    expect(LineSplitter.split(data).map((s) => jsonDecode(s)['kv']), [
      {'status': 404, 'source': 'cnb', 'reason': 'http'},
      <String, Object>{},
    ]);
    const custom = SocketException('Failed host lookup: nas.example.org');
    expect(updateFailure(custom), {'reason': 'dns'});
    expect(updateSource(Uri.parse('https://nas.example.org/x')), 'other');
  });

  test('one 300ms launch hitch or four janks, at most one burst per 2s', () {
    final monitor = UiJankMonitor();
    bool sample(int time, int ms) =>
        monitor.sample(time, ms * 1000, 0, ms * 1000, 0, 60);
    expect(sample(0, 300), isTrue);
    expect(sample(1, 300), isFalse);
    for (final time in [3000, 3400, 3600]) {
      expect(sample(time, 80), isFalse);
    }
    expect(sample(4000, 80), isTrue);
    expect(monitor.summary()['jank'], 6);
    expect(sample(65000, 16), isFalse);
    expect(monitor.summary()['frames'], 1);
  });

  testWidgets('Windows engines share one log maintenance schedule', (
    tester,
  ) async {
    final timers = <Timer>[];
    var scans = 0;
    void attach({required bool windows, required bool secondary}) {
      runZoned(
        () => scheduleLogMaintenance(
          () => scans++,
          windows: windows,
          secondaryWindow: secondary,
        ),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, callback) {
            final timer = parent.createPeriodicTimer(zone, period, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
    }

    attach(windows: true, secondary: false);
    attach(windows: true, secondary: true);
    attach(windows: true, secondary: true);
    await tester.pump(const Duration(seconds: 4));
    expect(scans, 1);
    await tester.pump(const Duration(seconds: 56));
    expect(scans, 2);
    attach(windows: false, secondary: true);
    await tester.pump(const Duration(seconds: 4));
    expect(scans, 3);
    for (final timer in timers) {
      timer.cancel();
    }
  });

  test('two slots, retention and quota leave unrelated files alone', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final current = File('${dir.path}/app-12-20260102.jsonl');
    for (final value in [1, 2, 3]) {
      appendRotating(current, [value, value, value], 4);
    }
    expect(logFiles(dir), hasLength(2));
    expect(current.readAsBytesSync(), [3, 3, 3]);
    final old = File('${dir.path}/hang-12-123.log')..writeAsStringSync('old');
    old.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    final other = File('${dir.path}/personal.txt')
      ..writeAsStringSync('untouched');
    pruneLogs(dir, 5);
    expect(old.existsSync(), isFalse);
    expect(logFiles(dir), hasLength(1));
    expect(other.existsSync(), isTrue);
  });

  test('decode every zip member, reject private fields and raw panic text', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    const private =
        'alice@example.org Bearer APITOKEN 192.0.2.1 2001:db8::1 '
        '/sandbox/profiles/alice C:\\Profiles\\alice password=secret verifyCode=123456';
    final row = jsonEncode({
      'ts': '2026-01-02T00:00:00Z',
      'ev': 'jank_burst',
      'pid': 1,
      'proc': 'alice',
      'sid': 'alice',
      'password': 'secret',
      'kv': {'count': 4, 'token': private, 'phase': private, 'code': 123456},
    });
    for (final prefix in ['app', 'native', 'helper-viewer']) {
      File('${dir.path}/$prefix-1-20260102.jsonl')
          .writeAsStringSync('$row\n$private\n');
    }
    for (final name in [
      'crash-go-20260102.log',
      'helper-agent-20260102.stderr.log',
      'hang-1-20260102.log',
      'session-proc-12-20260102.stderr.log',
    ]) {
      File('${dir.path}/$name')
          .writeAsStringSync('panic: $private\n/sandbox/profiles/alice/main.go:24\n');
    }
    File('${dir.path}/app-secret-1.jsonl').writeAsStringSync(private);
    final bundle = buildBundle(dir.path, {}, jsonEncode({'reason': private}));
    final zip = ZipDecoder().decodeBytes(bundle.bytes, verify: true);
    expect(zip.files, hasLength(9));
    expect(bundle.bytes.length, lessThanOrEqualTo(10 * mib));
    for (final member in zip.files) {
      final contents = utf8.decode(member.content as List<int>);
      expect(
        '${member.name} $contents',
        isNot(
          matches(
            RegExp(
              r'@|Bearer|APITOKEN|\b(?:\d{1,3}\.){3}\d{1,3}\b|2001:db8::1|Users|profiles|Profiles|alice|secret|123456|password|verifyCode',
              caseSensitive: false,
            ),
          ),
        ),
      );
      if (member.name.endsWith('.jsonl')) {
        expect(jsonDecode(contents)['kv'], {'count': 4});
      }
    }
  });

  test('export keeps stall stacks and side-channel step events without secrets', () {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final events = [
      'terminal-remote-set',
      'terminal-answer-created',
      'terminal-gather-timeout',
      'terminal-stall',
      'files-accepted',
      'files-offer-received',
      'files-gather-done',
      'files-answer-sent',
      'files-stall',
    ];
    File('${dir.path}/helper-terminal-client-20260102.jsonl').writeAsStringSync(
      '${events.map((e) => jsonEncode({'ts': '2026-01-02T00:00:00Z', 'ev': e, 'kv': {}})).join('\n')}\n',
    );
    File('${dir.path}/crash-go-20260102.log').writeAsStringSync(
      [
        '[stall terminal-answer role=terminal-client at=2026-01-02T12:40:00Z]',
        'goroutine 42 [select, 1 minutes]:',
        'github.com/pion/ice/v4.(*Agent).GatherCandidates(0xc000123456, 0x1)',
        '\t/sandbox/profiles/alice/go/pkg/mod/github.com/pion/ice/v4@v4.0.0/gather.go:123 +0x45',
        'github.com/pepedd864/open-remote/internal/terminal.exchange(0xc000abcdef)',
        '\t/sandbox/profiles/alice/src/open-remote/internal/terminal/transport.go:390 +0x120',
        '\t/sandbox/profiles/alice/src/personal_notes.go:73 +0x50',
      ].join('\n'),
    );
    final bundle = buildBundle(dir.path, {}, null);
    final zip = ZipDecoder().decodeBytes(bundle.bytes, verify: true);
    final jsonl = utf8.decode(
      zip.files.firstWhere((f) => f.name.endsWith('.jsonl')).content as List<int>,
    );
    for (final ev in events) {
      expect(jsonl, contains('"ev":"$ev"'));
    }
    final crash = utf8.decode(
      zip.files.firstWhere((f) => f.name == 'crash-go-20260102.log').content
          as List<int>,
    );
    expect(
      crash,
      contains('[stall terminal-answer role=terminal-client at=2026-01-02T12:40:00Z]'),
    );
    expect(crash, contains('goroutine 42 [select, 1 minutes]:'));
    expect(crash, contains('github.com/pion/ice/v4.(*Agent).GatherCandidates'));
    expect(crash, contains('gather.go:123'));
    expect(crash, contains('transport.go:390'));
    expect(crash, contains('source.go:73'));
    expect(crash, isNot(contains('personal_notes')));
    expect(crash, isNot(contains('alice')));
    expect(crash, isNot(contains('0xc000')));
  });

  test('buildBundle preserves allowlisted stall enums and works without log dir', () {
    final snapshot = jsonEncode({
      'type': 'openremote-stream-stall',
      'reason': 'decoderOutput',
      'detectedUtc': '2026-12-27T12:30:00.000Z',
      'viewerPlatform': 'iOS',
      'hostPlatform': 'macOS',
      'video': {
        'codec': 'h265-hdr',
        'encoderBackend': 'videotoolbox',
        'gpuName': 'Apple M3 Secret',
      },
      'samples': [
        {
          'type': 'receive',
          'route': 'direct',
          'networkType': 'wifi',
          'routeProtocol': 'udp',
          'localCandidateType': 'host',
          'relayId': 'deadbeef1234',
        },
        {
          'type': 'hostVideo',
          'captureSource': 'sck',
          'gccUsage': 'normal',
        },
      ],
    });
    final bundle = buildBundle(null, {'version': '0.4.3'}, snapshot);
    final zip = ZipDecoder().decodeBytes(bundle.bytes, verify: true);
    final stall = jsonDecode(
      utf8.decode(zip.findFile('stall.json')!.content as List<int>),
    ) as Map<String, dynamic>;
    expect(stall['reason'], 'decoderOutput');
    expect(stall['detectedUtc'], '2026-12-27T12:30:00.000Z');
    expect(stall['video']['codec'], 'h265-hdr');
    expect(stall['video']['encoderBackend'], 'videotoolbox');
    expect(stall['video']['gpuName'], isNull);
    expect(stall['samples'][0]['type'], 'receive');
    expect(stall['samples'][0]['networkType'], 'wifi');
    expect(stall['samples'][0]['relayId'], isNull);
    expect(stall['samples'][1]['captureSource'], 'sck');
  });
}
