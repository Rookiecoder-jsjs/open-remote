// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_native/src/linux_remote.dart' show DecodeFailureWatch;
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('openremote_native/remote');
const _software = '本机只能用 CPU 解码 H.265，画面可能卡顿';
const _failed = '本机无法解码画面';
const _codecs = [
  {'codec': 'h265', 'hardware': true, 'softwareDecode': true},
  {'codec': 'h264', 'hardware': true},
];

/// Opens a session page and returns its event sender and sent commands.
Future<(Future<void> Function(Map<String, Object?>), List<Map<Object?, Object?>>)> _open(
  WidgetTester tester, {
  required bool phone,
  TargetPlatform? platform,
  String? choice,
}) async {
  debugDefaultTargetPlatformOverride =
      platform ?? (phone ? TargetPlatform.android : TargetPlatform.windows);
  tester.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({'viewer.videoDecoder': ?choice});
  final commands = <Map<Object?, Object?>>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    if (call.method == 'viewerStart') return {'id': 'decode', 'textureId': 1};
    if (call.method == 'viewerQuality') {
      commands.add((call.arguments as Map)['command'] as Map<Object?, Object?>);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  const target = RemoteTarget(server: 'https://relay.example.com', token: 'test', source: 'source', target: 'decode');
  await tester.pumpWidget(MaterialApp(
    theme: ORTheme.build(brightness: Brightness.light),
    locale: const Locale('zh'),
    supportedLocales: const [Locale('zh')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: phone
        ? const PhoneSessionPage(deviceName: 'PC', remote: target)
        : const Scaffold(body: SessionPreviewPage(menuOpen: false, remote: target)),
  ));
  await tester.pump();
  Future<void> event(Map<String, Object?> data) async {
    await messenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall('viewerEvent', {'id': 'decode', 'event': data})),
      (_) {},
    );
    await tester.pump();
  }

  await event({'kind': 'accepted', 'mode': 'control'});
  await event({'kind': 'video-size', 'width': 1280, 'height': 720});
  await tester.pump(const Duration(seconds: 1));
  return (event, commands);
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 20));
  debugDefaultTargetPlatformOverride = null;
}

Object? _codecRequest(List<Map<Object?, Object?>> commands, String codec) =>
    commands.singleWhere((c) => c.containsValue(codec))['id'];

void main() {
  test('reports a decoder without pictures once, and again after it recovered', () {
    final watch = DecodeFailureWatch();
    var ms = 0;
    int run(bool decoded, int frames, [int step = 100]) {
      var reports = 0;
      for (var i = 0; i < frames; i++) {
        if (watch.observe(decoded: decoded, at: Duration(milliseconds: ms += step))) reports++;
      }
      return reports;
    }

    expect(run(true, 10), 0);
    expect(run(false, 20), 0, reason: 'a short loss recovers on a keyframe');
    expect(run(true, 1), 0);
    expect(run(false, 100), 1);
    expect(run(true, 1), 0);
    expect(run(false, 20, 2000), 0, reason: 'the video paused in between');
    expect(run(false, 40), 1);
  });

  for (final phone in [false, true]) {
    final name = phone ? 'phone' : 'desktop';

    testWidgets('$name offers H.264 once when H.265 decodes on the CPU', (tester) async {
      final (event, commands) = await _open(tester, phone: phone);
      await event({'kind': 'decoder', 'decoder': 'H.265 · CPU → GPU'});
      expect(find.text(_software), findsNothing, reason: 'the codecs are not known yet');
      await event({'kind': 'codec-options', 'codec': 'h265', 'codecPreference': 'auto', 'codecs': _codecs});
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_software), findsOneWidget);
      commands.clear();
      await tester.tap(find.text('改用 H.264'));
      await tester.pump();
      final id = _codecRequest(commands, 'h264');
      expect(find.text(_software), findsNothing);

      await event({'kind': 'codec-applied', 'id': id, 'codec': 'h265', 'codecPreference': 'auto', 'codecs': _codecs});
      await event({'kind': 'decoder', 'decoder': 'H.265 · CPU'});
      expect(find.text(_software), findsNothing);
      await _close(tester);
    });

    testWidgets('$name reports a picture that cannot be decoded', (tester) async {
      final (event, commands) = await _open(tester, phone: phone);
      await event({'kind': 'codec-options', 'codec': 'h265', 'codecPreference': 'auto', 'codecs': _codecs});
      await event({'kind': 'decode-failed'});
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_failed), findsOneWidget);
      commands.clear();
      await tester.tap(find.text('改用 H.264'));
      await tester.pump();
      final id = _codecRequest(commands, 'h264');

      await event({'kind': 'codec-applied', 'id': id, 'codec': 'h264', 'codecPreference': 'h264', 'codecs': _codecs});
      await event({'kind': 'decode-failed'});
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_failed), findsOneWidget);
      expect(find.text('改用 H.264'), findsNothing);
      expect(find.text('可在控制菜单的「本机解码」中切换软解'), findsOneWidget);
      await event({'kind': 'ended'});
      expect(find.text(_failed), findsNothing);
      await _close(tester);
    });
  }

  testWidgets('iOS decode failure suggests reconnecting without software decode', (tester) async {
    final (event, _) = await _open(tester, phone: true, platform: TargetPlatform.iOS);
    await event({'kind': 'codec-options', 'codec': 'h264', 'codecPreference': 'auto', 'codecs': const [{'codec': 'h264', 'hardware': true}]});
    await event({'kind': 'decode-failed'});
    expect(find.text(_failed), findsOneWidget);
    expect(find.text('请重新连接后再试'), findsOneWidget);
    await event({'kind': 'ended'});
    await _close(tester);
  });

  for (final (reason, choice, preference, decoder) in [
    ('the user chose software decoding', 'h265:software', 'auto', 'H.265 · CPU'),
    ('the user chose H.265 in the session', null, 'h265', 'H.265 · CPU'),
    ('the GPU decodes', null, 'auto', 'H.265 · D3D11 (GPU)'),
    ('the video is H.264', null, 'auto', 'H.264 · CPU'),
  ]) {
    testWidgets('no CPU notice when $reason', (tester) async {
      final (event, _) = await _open(tester, phone: false, choice: choice);
      await event({'kind': 'codec-options', 'codec': 'h265', 'codecPreference': preference, 'codecs': _codecs});
      await event({'kind': 'decoder', 'decoder': decoder});
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_software), findsNothing);
      await _close(tester);
    });
  }
}
