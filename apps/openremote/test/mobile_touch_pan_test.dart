// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _sessionChannel = MethodChannel('openremote/session_window');
const _remoteChannel = MethodChannel('openremote_native/remote');

const _windowsHost = RemoteTarget(
  server: 'https://remote.example.com',
  token: 'test',
  source: 'source',
  target: 'target',
  platform: 'windows',
);

const _hostPrefsKey =
    'session.host.phone.["https://remote.example.com","device","target"].options';

class _TouchPanHarness {
  _TouchPanHarness({required this.tester, required this.inputs});

  final WidgetTester tester;
  final List<Map<Object?, Object?>> inputs;

  Future<void> viewerEvent(Map<String, Object?> event) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _remoteChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('viewerEvent', {'id': 'mobile-touch-pan', 'event': event}),
      ),
      (_) {},
    );
    await tester.pump();
  }

  Rect get pictureRect => tester.getRect(find.byType(Texture));

  List<Map<Object?, Object?>> ofKind(String kind) => [
    for (final e in inputs)
      if (e['kind'] == kind) e,
  ];
}

Future<_TouchPanHarness> _pumpTouchSession(
  WidgetTester tester, {
  bool nativeTouchSupported = false,
  bool nativeTouch = false,
  Size viewportSize = const Size(960, 540),
}) async {
  SharedPreferences.setMockInitialValues({
    _hostPrefsKey: jsonEncode({
      'touchMode': true,
      'nativeTouch': nativeTouch,
      'drawCursorLocally': true,
      'virtualKeys': {
        'visible': false,
        'layout': 'builtin-standard',
      },
    }),
  });
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = viewportSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final messenger = tester.binding.defaultBinaryMessenger;
  final inputs = <Map<Object?, Object?>>[];

  messenger.setMockMethodCallHandler(_sessionChannel, (call) async {
    if (call.method == 'capabilities') return const <String, Object?>{};
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_sessionChannel, null));

  messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
    switch (call.method) {
      case 'viewerStart':
        return {'id': 'mobile-touch-pan', 'textureId': 1};
      case 'viewerInput':
        final input = (call.arguments as Map)['input'] as Map<Object?, Object?>;
        inputs.add(input);
        return null;
      default:
        return null;
    }
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));

  await tester.pumpWidget(
    MaterialApp(
      theme: ORTheme.build(brightness: Brightness.dark),
      home: const PhoneSessionPage(
        deviceName: 'Remote Windows',
        landscape: true,
        remote: _windowsHost,
      ),
    ),
  );
  await tester.pump();

  final h = _TouchPanHarness(tester: tester, inputs: inputs);
  await h.viewerEvent({'kind': 'accepted', 'mode': 'control'});
  await h.viewerEvent({'kind': 'video-size', 'width': 1920, 'height': 1080});
  await h.viewerEvent({
    'kind': 'quality-ready',
    if (nativeTouchSupported) 'nativeTouch': true,
  });
  await tester.pumpAndSettle();
  return h;
}

Offset _expectedNormalized(Offset point, Rect picture) => Offset(
  ((point.dx - picture.left) / picture.width).clamp(0.0, 1.0),
  ((point.dy - picture.top) / picture.height).clamp(0.0, 1.0),
);

void main() {
  testWidgets(
    'touch mode keeps direct drag at 1.0x, pans on single-finger drag when zoomed, and long-press drags remote left button',
    (tester) async {
      final h = await _pumpTouchSession(tester);
      final fitted = h.pictureRect;
      h.inputs.clear();

      // 1) At 1.0x, immediate single-finger drag sends remote left-button drag.
      final unzoomedDrag = await tester.startGesture(
        fitted.center - const Offset(80, 0),
        kind: PointerDeviceKind.touch,
      );
      await unzoomedDrag.moveBy(const Offset(40, 0));
      await unzoomedDrag.moveBy(const Offset(40, 10));
      await unzoomedDrag.up();
      await tester.pump();

      final unzoomedClicks = h.ofKind('click');
      expect(unzoomedClicks.length, 2);
      expect(unzoomedClicks.first['button'], 0);
      expect(unzoomedClicks.first['down'], isTrue);
      expect(unzoomedClicks.last['button'], 0);
      expect(unzoomedClicks.last['down'], isFalse);
      expect(h.ofKind('move'), isNotEmpty);
      expect(h.pictureRect, fitted);

      // 2) Pinch continuously from 1.0x across the zoom threshold (> 1.02x) to ~2x.
      h.inputs.clear();
      final center = fitted.center;
      final pinchLeft = await tester.startGesture(
        center - const Offset(60, 0),
        kind: PointerDeviceKind.touch,
      );
      final pinchRight = await tester.startGesture(
        center + const Offset(60, 0),
        kind: PointerDeviceKind.touch,
      );
      for (var i = 0; i < 4; i++) {
        await pinchLeft.moveBy(const Offset(-20, 0));
        await pinchRight.moveBy(const Offset(20, 0));
        await tester.pump();
      }
      await pinchLeft.up();
      await pinchRight.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 650));

      final zoomed = h.pictureRect;
      expect(zoomed.width, greaterThan(fitted.width * 1.5));
      expect(h.inputs, isEmpty);

      // 3) When zoomed in, immediate single-finger drag pans the screen without sending remote input.
      final panFinger = await tester.startGesture(
        center,
        kind: PointerDeviceKind.touch,
      );
      await panFinger.moveBy(const Offset(-30, -15));
      await panFinger.moveBy(const Offset(-90, -45));
      await panFinger.up();
      await tester.pump();

      final panned = h.pictureRect;
      expect(panned.left, lessThan(zoomed.left - 50));
      expect(panned.top, lessThan(zoomed.top - 20));
      expect(h.inputs, isEmpty);

      // 4) When zoomed in, single-finger tap clicks the exact panned remote coordinates.
      final tapPoint = center + const Offset(60, -30);
      await tester.tapAt(tapPoint, kind: PointerDeviceKind.touch);
      await tester.pump();

      final expectedTap = _expectedNormalized(tapPoint, panned);
      final tapClicks = h.ofKind('click');
      expect(tapClicks.length, 2);
      expect(tapClicks.first['button'], 0);
      expect(tapClicks.first['down'], isTrue);
      expect(tapClicks.last['down'], isFalse);
      expect(tapClicks.first['x'], closeTo(expectedTap.dx, 0.005));
      expect(tapClicks.first['y'], closeTo(expectedTap.dy, 0.005));
      expect(h.pictureRect, panned);

      // 5) When zoomed in, long-press (300ms) + drag sends remote left-button drag without panning.
      h.inputs.clear();
      final dragStart = center - const Offset(50, 20);
      final dragEnd = dragStart + const Offset(110, 40);
      final hold = await tester.startGesture(
        dragStart,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 350));

      final downClicks = h.ofKind('click');
      expect(downClicks.length, 1);
      expect(downClicks.single['button'], 0);
      expect(downClicks.single['down'], isTrue);
      final expectedStart = _expectedNormalized(dragStart, panned);
      expect(downClicks.single['x'], closeTo(expectedStart.dx, 0.005));
      expect(downClicks.single['y'], closeTo(expectedStart.dy, 0.005));

      await hold.moveTo(dragStart + const Offset(55, 20));
      await tester.pump();
      await hold.moveTo(dragEnd);
      await tester.pump();
      await hold.up();
      await tester.pump();

      final expectedEnd = _expectedNormalized(dragEnd, panned);
      final dragClicks = h.ofKind('click');
      expect(dragClicks.length, 2);
      expect(dragClicks.last['button'], 0);
      expect(dragClicks.last['down'], isFalse);
      expect(dragClicks.last['x'], closeTo(expectedEnd.dx, 0.005));
      expect(dragClicks.last['y'], closeTo(expectedEnd.dy, 0.005));
      expect(h.ofKind('move').last['x'], closeTo(expectedEnd.dx, 0.005));
      expect(h.ofKind('move').last['y'], closeTo(expectedEnd.dy, 0.005));
      expect(h.pictureRect, panned);

      // 6) Two-finger parallel drag still sends wheel scroll while zoomed.
      h.inputs.clear();
      final scrollLeft = await tester.startGesture(
        center - const Offset(40, 0),
        kind: PointerDeviceKind.touch,
      );
      final scrollRight = await tester.startGesture(
        center + const Offset(40, 0),
        kind: PointerDeviceKind.touch,
      );
      for (var i = 0; i < 4; i++) {
        await scrollLeft.moveBy(const Offset(0, -10));
        await scrollRight.moveBy(const Offset(0, -10));
        await tester.pump();
      }
      await scrollLeft.up();
      await scrollRight.up();
      await tester.pump();
      expect(h.ofKind('wheel'), isNotEmpty);
      expect(h.pictureRect, panned);

      // 7) Pinch back to 1.0x and verify immediate single-finger drag sends remote drag again.
      h.inputs.clear();
      final unpinchLeft = await tester.startGesture(
        center - const Offset(140, 0),
        kind: PointerDeviceKind.touch,
      );
      final unpinchRight = await tester.startGesture(
        center + const Offset(140, 0),
        kind: PointerDeviceKind.touch,
      );
      for (var i = 0; i < 5; i++) {
        await unpinchLeft.moveBy(const Offset(22, 0));
        await unpinchRight.moveBy(const Offset(-22, 0));
        await tester.pump();
      }
      await unpinchLeft.up();
      await unpinchRight.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 650));

      expect(h.pictureRect.width, closeTo(fitted.width, 0.5));
      expect(h.inputs, isEmpty);

      final directAgain = await tester.startGesture(
        center - const Offset(60, 0),
        kind: PointerDeviceKind.touch,
      );
      await directAgain.moveBy(const Offset(35, 0));
      await directAgain.moveBy(const Offset(35, 0));
      await directAgain.up();
      await tester.pump();

      final restoredClicks = h.ofKind('click');
      expect(restoredClicks.length, 2);
      expect(restoredClicks.first['down'], isTrue);
      expect(restoredClicks.last['down'], isFalse);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'zoomed native multi-touch never fires long-press mouse drag',
    (tester) async {
      final h = await _pumpTouchSession(
        tester,
        nativeTouchSupported: true,
        nativeTouch: false,
      );
      final center = h.pictureRect.center;

      // Zoom in while native multi-touch is off.
      final pinchLeft = await tester.startGesture(
        center - const Offset(60, 0),
        kind: PointerDeviceKind.touch,
      );
      final pinchRight = await tester.startGesture(
        center + const Offset(60, 0),
        kind: PointerDeviceKind.touch,
      );
      await pinchLeft.moveBy(const Offset(-60, 0));
      await pinchRight.moveBy(const Offset(60, 0));
      await pinchLeft.up();
      await pinchRight.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 650));

      // Enable native multi-touch in the Operations panel while zoomed in.
      final s = S.of(tester.element(find.byType(PhoneSessionPage)));
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.byIcon(AppIcons.tune),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(s.nativeMultiTouch));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.byIcon(AppIcons.tune),
        ),
      );
      await tester.pumpAndSettle();
      h.inputs.clear();

      // Long-press and drag: must emit native touch frames only, zero mouse clicks.
      final finger = await tester.startGesture(
        center,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 400));
      await finger.moveBy(const Offset(60, 20));
      await tester.pump(const Duration(milliseconds: 20));
      await finger.up();
      await tester.pump();

      expect(h.ofKind('touch'), isNotEmpty);
      expect(h.ofKind('click'), isEmpty);
      expect(h.ofKind('move'), isEmpty);

      await tester.pumpWidget(const SizedBox());
    },
  );
}
