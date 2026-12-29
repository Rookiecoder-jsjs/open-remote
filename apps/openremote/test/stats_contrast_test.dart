// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/session/network_overlay.dart';
import 'package:openremote_app/pages/session/stats_contrast.dart';
import 'package:openremote_ui/openremote_ui.dart';

void main() {
  const channel = MethodChannel('openremote_native/remote');
  const interval = Duration(milliseconds: 400);

  Widget stage(GlobalKey key, Widget video, {bool show = true}) {
    return MaterialApp(
      theme: ORTheme.build(brightness: Brightness.light),
      home: Stack(
        children: [
          Positioned(
            top: 46,
            left: 20,
            width: 600,
            height: 480,
            child: StatsPicture(key: key, child: video),
          ),
          if (show)
            Positioned(
              left: 420,
              top: 350,
              child: SessionNetworkOverlay(
                stats: sessionNetworkPreviewStats.copyWith(loss: 2.3),
                picture: key,
                showAutoQuality: true,
              ),
            ),
        ],
      ),
    );
  }

  const native = Padding(
    padding: EdgeInsets.fromLTRB(100, 50, 0, 30),
    child: StatsNativeVideo(
      id: 'native-view',
      child: ColoredBox(color: Colors.black),
    ),
  );

  void respond(
    WidgetTester tester,
    Future<Object?> Function(MethodCall) handler,
  ) {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      handler,
    );
  }

  final metrics = find.byType(ORStatsOverlay);
  bool light(WidgetTester tester) =>
      tester.widget<ORStatsOverlay>(metrics).lightBackground;

  testWidgets(
    'only the patch under the overlay determines Flutter picture luma',
    (tester) async {
      final picture = GlobalKey();
      for (final bright in [true, false]) {
        await tester.pumpWidget(
          stage(
            picture,
            Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: bright ? Colors.black : Colors.white),
                Positioned(
                  right: 0,
                  bottom: 0,
                  width: 205,
                  height: 185,
                  child: ColoredBox(
                    color: bright ? Colors.white : Colors.black,
                  ),
                ),
              ],
            ),
          ),
        );
        final source = tester.renderObject<RenderStatsPicture>(
          find.byKey(picture),
        );
        final overlay = tester.renderObject<RenderBox>(metrics);
        final value = await tester.runAsync(() => source.sample(overlay));
        expect(value, bright ? 255 : 0);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'native crop follows the drawn picture and all normal rows switch together',
    (tester) async {
      final picture = GlobalKey();
      int? sample = 230;
      final calls = <MethodCall>[];
      respond(tester, (call) async {
        calls.add(call);
        return sample;
      });
      await tester.pumpWidget(stage(picture, native));
      await tester.pump();
      expect(calls.single.method, 'viewerRegionLuma');
      final args = calls.single.arguments as Map;
      expect(args['id'], 'native-view');
      final panel = tester.getRect(metrics);
      expect(args['crop'], [
        (panel.left - 120) / 500,
        (panel.top - 96) / 400,
        (panel.right - 120) / 500,
        (panel.bottom - 96) / 400,
      ]);

      Future<void> check(int? value, bool expected) async {
        sample = value;
        await tester.pump(interval);
        await tester.pump();
        expect(light(tester), expected);
        expect(tester.getRect(metrics), panel);
        final colors = tester.element(metrics).or.colors;
        final rows = tester.widgetList<Text>(
          find.descendant(of: metrics, matching: find.byType(Text)),
        );
        expect(rows, hasLength(9));
        expect(
          rows.where((e) => e.style?.color == ORAccent.red.dark),
          hasLength(1),
        );
        final normal = expected ? colors.statsTextOnLight : colors.statsText;
        expect(rows.where((e) => e.style?.color == normal), hasLength(8));
        expect(normal.a, closeTo(0.67, 0.005));
      }

      expect(light(tester), isTrue);
      await check(
        30,
        true,
      ); // One dark frame or a dropout should not flip the text.
      await check(null, true);
      await check(30, true);
      await check(30, false);
      await check(240, false);
      await check(160, false);
      await check(239, false);
      await check(238, true);
      await check(150, true);
      await tester.pumpWidget(stage(picture, native, show: false));
      final count = calls.length;
      await tester.pump(const Duration(seconds: 2));
      expect(calls.length, count);
    },
  );

  testWidgets(
    'a stalled readback cannot queue reads or update a disposed overlay',
    (tester) async {
      final reply = Completer<int>();
      var calls = 0;
      respond(tester, (_) {
        calls++;
        return reply.future;
      });
      await tester.pumpWidget(stage(GlobalKey(), native));
      await tester.pump(const Duration(seconds: 3));
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      reply.complete(240);
      await tester.pump(const Duration(seconds: 2));
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
