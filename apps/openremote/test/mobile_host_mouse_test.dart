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
import 'package:openremote_app/mobile_input.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _sessionChannel = MethodChannel('openremote/session_window');
const _remoteChannel = MethodChannel('openremote_native/remote');
const _captureHint = ValueKey('pointer-capture-hint');

const _windowsHost = RemoteTarget(
  server: 'https://remote.example.com',
  token: 'test',
  source: 'source',
  target: 'target',
  platform: 'windows',
);

const _hostPrefsKey =
    'session.host.phone.["https://remote.example.com","device","target"].options';

class _SessionHarness {
  _SessionHarness({
    required this.tester,
    required this.inputs,
    required this.quality,
    required this.captureCalls,
  });

  final WidgetTester tester;
  final List<Map<Object?, Object?>> inputs;
  final List<Map<Object?, Object?>> quality;
  final List<bool> captureCalls;

  Future<void> nativeSessionEvent(
    String method,
    Object? args, {
    Duration elapsed = const Duration(milliseconds: 16),
  }) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _sessionChannel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
    await tester.pump(elapsed);
  }

  Future<void> viewerEvent(Map<String, Object?> event) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _remoteChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('viewerEvent', {'id': 'mobile-host-mouse', 'event': event}),
      ),
      (_) {},
    );
    await tester.pump();
  }

  Future<void> toggleOperations() async {
    await tester.tap(
      find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.byIcon(AppIcons.tune),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openMousePanel() async {
    await toggleOperations();
    final controls = find.byKey(const ValueKey('session-panel-controls'));
    final peripherals = find.descendant(of: controls, matching: find.text('Peripherals'));
    await tester.scrollUntilVisible(
      peripherals.hitTestable(),
      140,
      scrollable: find.descendant(of: controls, matching: find.byType(Scrollable)).first,
    );
    await tester.tap(peripherals);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mouse'));
    await tester.pumpAndSettle();
  }

  Rect get pictureRect => tester.getRect(find.byType(Texture));

  List<Map<Object?, Object?>> ofKind(String kind) => [
    for (final e in inputs)
      if (e['kind'] == kind) e,
  ];
}

Future<_SessionHarness> _pumpMobileSession(
  WidgetTester tester, {
  required TargetPlatform platform,
  required bool touchMode,
  required bool drawCursorLocally,
  bool virtualKeysVisible = false,
  bool immersiveMouse = true,
  double mouseSensitivity = 1.0,
  Size viewportSize = const Size(1280, 720),
  Map<String, Object?> capabilities = const {},
}) async {
  SharedPreferences.setMockInitialValues({
    _hostPrefsKey: jsonEncode({
      'touchMode': touchMode,
      'drawCursorLocally': drawCursorLocally,
      'virtualKeys': {
        'visible': virtualKeysVisible,
        'layout': 'builtin-standard',
      },
    }),
    MobileInputSettings.prefsKey: jsonEncode({
      'immersiveMouse': immersiveMouse,
      'mouseSensitivity': mouseSensitivity,
    }),
  });
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = viewportSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final messenger = tester.binding.defaultBinaryMessenger;
  final inputs = <Map<Object?, Object?>>[];
  final quality = <Map<Object?, Object?>>[];
  final captureCalls = <bool>[];

  messenger.setMockMethodCallHandler(_sessionChannel, (call) async {
    switch (call.method) {
      case 'capabilities':
        return capabilities;
      case 'setPointerCapture':
        captureCalls.add(call.arguments == true);
        return null;
      default:
        return null;
    }
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_sessionChannel, null));

  messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
    switch (call.method) {
      case 'viewerStart':
        return {'id': 'mobile-host-mouse', 'textureId': 1};
      case 'viewerInput':
        final input = (call.arguments as Map)['input'] as Map<Object?, Object?>;
        inputs.add(input);
        return null;
      case 'viewerQuality':
        final command =
            (call.arguments as Map)['command'] as Map<Object?, Object?>;
        quality.add(command);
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

  final harness = _SessionHarness(
    tester: tester,
    inputs: inputs,
    quality: quality,
    captureCalls: captureCalls,
  );
  await harness.viewerEvent({'kind': 'accepted', 'mode': 'control'});
  await harness.viewerEvent({'kind': 'video-size', 'width': 1920, 'height': 1080});
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
  return harness;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RelativeDeltaAccumulator', () {
    test('accumulates sub-pixel deltas, splits >1200 flicks, and resets cleanly', () {
      final acc = RelativeDeltaAccumulator();

      // 5 micro pushes of 0.3 => total 1.5, emits two 1px steps with remainder -0.5 -> +0.1
      var sumX = 0;
      for (var i = 0; i < 5; i++) {
        for (final step in acc.push(0.3, 0.0)) {
          sumX += step.dx;
        }
      }
      expect(sumX, 1);
      // One more 0.3 push crosses 0.5 -> emits the second 1px step (6 * 0.3 = 1.8 -> 2).
      for (final step in acc.push(0.3, 0.0)) {
        sumX += step.dx;
      }
      expect(sumX, 2);

      // Reset discards fractional remainder so next gesture starts unbiased.
      acc.reset();
      expect(acc.push(0.4, -0.4), isEmpty);
      acc.reset();
      expect(acc.push(0.4, 0.0), isEmpty);

      // Large flick splits into bounded [-1200, 1200] protocol packets without loss.
      acc.reset();
      final flick = acc.push(2600.0, -2500.0);
      expect(flick, [
        (dx: 1200, dy: -1200),
        (dx: 1200, dy: -1200),
        (dx: 200, dy: -100),
      ]);

      // Non-finite inputs are ignored.
      expect(acc.push(double.nan, 10), isEmpty);
      expect(acc.push(10, double.infinity), isEmpty);
    });
  });

  group('ImmersiveMouseController host cursor & true lock state', () {
    test('disables forced local cursor in host mouse mode and tracks OS confirmation', () {
      final calls = <bool>[];
      final controller = ImmersiveMouseController(
        settingEnabled: true,
        forwardHardware: true,
        hostMouseMode: true,
        onCaptureDesiredChanged: calls.add,
      );

      controller.update(
        mouseConnected: true,
        sessionControllable: true,
        appForeground: true,
      );
      expect(controller.shouldCapture, isTrue);
      expect(controller.forcesLocalCursor, isFalse);
      // OS has not confirmed lock yet (e.g. iPadOS Split View denied).
      expect(controller.platformCaptured, isFalse);
      expect(controller.isEffectivelyLocked, isFalse);
      expect(calls, [true]);

      // OS confirms lock.
      controller.update(platformCaptured: true);
      expect(controller.platformCaptured, isTrue);
      expect(controller.isEffectivelyLocked, isTrue);

      // Opening an overlay suspends OS capture but preserves effective lock
      // state so the Mouse panel still offers "Locked" / "Unlock".
      controller.update(overlayOpen: true);
      expect(controller.shouldCapture, isFalse);
      expect(controller.platformCaptured, isFalse);
      expect(controller.isEffectivelyLocked, isTrue);
      // Async native release callback arriving while overlay is open must not
      // clobber the pre-overlay confirmation.
      controller.update(platformCaptured: false);
      expect(controller.isEffectivelyLocked, isTrue);

      // Explicit pause via UI / shortcut clears lock and keeps it paused after overlay closes.
      expect(controller.setShortcutPaused(true), isFalse);
      expect(controller.isEffectivelyLocked, isFalse);
      controller.update(overlayOpen: false);
      expect(controller.shouldCapture, isFalse);

      // Resuming requests capture again.
      expect(controller.setShortcutPaused(false), isTrue);
      expect(controller.shouldCapture, isTrue);
      expect(calls, [true, false, true]);

      // Switching back to controller cursor mode re-enables forced local cursor.
      controller.update(hostMouseMode: false);
      expect(controller.forcesLocalCursor, isTrue);
    });
  });

  for (final platform in const [TargetPlatform.android, TargetPlatform.iOS]) {
    group('${platform.name}: mobile host mouse 360° relative input', () {
      testWidgets(
        'direct touch stays absolute regardless of host mouse option',
        (tester) async {
          final h = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: true,
            drawCursorLocally: false,
          );
          final picture = h.pictureRect;
          h.inputs.clear();

          final finger = await tester.startGesture(
            Offset(picture.left + picture.width * 0.2, picture.center.dy),
          );
          await tester.pump(const Duration(milliseconds: 16));
          for (var i = 0; i < 5; i++) {
            await finger.moveBy(Offset(picture.width * 0.12, 0));
            await tester.pump(const Duration(milliseconds: 16));
          }
          await finger.up();
          await tester.pump(const Duration(milliseconds: 16));

          expect(h.ofKind('move-relative'), isEmpty);
          expect(h.ofKind('move'), isNotEmpty);
          final clicks = h.ofKind('click');
          expect(clicks.length, 2);
          expect(clicks.every((c) => c['atPointer'] != true), isTrue);

          await tester.pumpWidget(const SizedBox());
        },
      );

      testWidgets(
        'trackpad 4x0.6 screen swipes: host mouse emits unbounded move-relative vs controller mouse clamped move',
        (tester) async {
          // 1. Controller mouse (主控端鼠标): sends absolute move clamped to 1.0.
          final controllerHarness = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: false,
            drawCursorLocally: true,
          );
          expect(
            find.byKey(const ValueKey('local-cursor-overlay')),
            findsOneWidget,
          );
          expect(
            controllerHarness.inputs.any(
              (e) => e['kind'] == 'cursor' && e['down'] == false,
            ),
            isTrue,
          );
          expect(
            controllerHarness.quality.any(
              (e) => e['kind'] == 'cursor-stream' && e['enabled'] == true,
            ),
            isTrue,
          );
          controllerHarness.inputs.clear();
          final ctrlPic = controllerHarness.pictureRect;
          for (var swipe = 0; swipe < 4; swipe++) {
            final finger = await tester.startGesture(
              Offset(ctrlPic.left + ctrlPic.width * 0.2, ctrlPic.center.dy),
            );
            await tester.pump(const Duration(milliseconds: 16));
            for (var step = 0; step < 10; step++) {
              await finger.moveBy(Offset(ctrlPic.width * 0.06, 0));
              await tester.pump(const Duration(milliseconds: 16));
            }
            await finger.up();
            await tester.pump(const Duration(milliseconds: 310));
          }
          final ctrlMoves = controllerHarness.ofKind('move');
          expect(controllerHarness.ofKind('move-relative'), isEmpty);
          expect(ctrlMoves.length, 40);
          expect(
            ctrlMoves.where((e) => (e['x'] as num).toDouble() >= 0.999).length,
            greaterThan(25),
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump();

          // 2. Host mouse (被控端鼠标): sends continuous move-relative with no edge cap.
          final hostHarness = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: false,
            drawCursorLocally: false,
          );
          expect(
            find.byKey(const ValueKey('local-cursor-overlay')),
            findsNothing,
          );
          expect(
            hostHarness.inputs.any(
              (e) => e['kind'] == 'cursor' && e['down'] == true,
            ),
            isTrue,
          );
          expect(
            hostHarness.quality.any(
              (e) => e['kind'] == 'cursor-stream' && e['enabled'] == false,
            ),
            isTrue,
          );
          hostHarness.inputs.clear();

          final pic = hostHarness.pictureRect;
          var forwardSum = 0;
          for (var swipe = 0; swipe < 4; swipe++) {
            final finger = await tester.startGesture(
              Offset(pic.left + pic.width * 0.2, pic.center.dy),
            );
            await tester.pump(const Duration(milliseconds: 16));
            // Touching down to start a new swipe must NOT jump back or send move.
            expect(hostHarness.ofKind('move'), isEmpty);
            for (var step = 0; step < 10; step++) {
              await finger.moveBy(Offset(pic.width * 0.06, 0));
              await tester.pump(const Duration(milliseconds: 16));
            }
            await finger.up();
            await tester.pump(const Duration(milliseconds: 310));
          }

          final forwardRel = hostHarness.ofKind('move-relative');
          expect(hostHarness.ofKind('move'), isEmpty);
          expect(forwardRel.length, 40);
          for (final e in forwardRel) {
            final dx = (e['dx'] as num).toInt();
            expect(dx, greaterThan(0));
            forwardSum += dx;
          }
          // 4 * 0.6 screen width * 1.4 trackpad gain * 1920 video width ≈ 6451 host px.
          expect(forwardSum, closeTo(6451, 30));

          // Reverse 3 steps emits negative dx cleanly without edge jump.
          hostHarness.inputs.clear();
          final rev = await tester.startGesture(
            Offset(pic.left + pic.width * 0.8, pic.center.dy),
          );
          await tester.pump(const Duration(milliseconds: 16));
          for (var step = 0; step < 3; step++) {
            await rev.moveBy(Offset(-pic.width * 0.06, 0));
            await tester.pump(const Duration(milliseconds: 16));
          }
          await rev.up();
          await tester.pump(const Duration(milliseconds: 16));
          final revRel = hostHarness.ofKind('move-relative');
          expect(revRel.length, 3);
          expect(revRel.every((e) => (e['dx'] as num) < 0), isTrue);
          expect(hostHarness.ofKind('move'), isEmpty);

          // Tap click in host mouse mode uses atPointer:true with no preceding absolute move.
          hostHarness.inputs.clear();
          await tester.tapAt(pic.center);
          await tester.pump(const Duration(milliseconds: 16));
          expect(hostHarness.ofKind('move'), isEmpty);
          final taps = hostHarness.ofKind('click');
          expect(taps.length, 2);
          expect(taps[0]['down'], isTrue);
          expect(taps[1]['down'], isFalse);
          expect(taps.every((e) => e['atPointer'] == true), isTrue);

          // Long-press drag sends atPointer left button down -> move-relative -> atPointer button up.
          hostHarness.inputs.clear();
          final drag = await tester.startGesture(pic.center);
          await tester.pump(const Duration(milliseconds: 350));
          await drag.moveBy(const Offset(48, 0));
          await tester.pump(const Duration(milliseconds: 16));
          await drag.up();
          await tester.pump(const Duration(milliseconds: 16));
          expect(hostHarness.ofKind('move'), isEmpty);
          expect(hostHarness.ofKind('move-relative'), isNotEmpty);
          final dragClicks = hostHarness.ofKind('click');
          expect(dragClicks.length, 2);
          expect(dragClicks[0]['down'], isTrue);
          expect(dragClicks[1]['down'], isFalse);
          expect(dragClicks.every((e) => e['atPointer'] == true), isTrue);

          // Two-finger right-click tap sends atPointer right click with no absolute move.
          hostHarness.inputs.clear();
          final f1 = await tester.startGesture(pic.center - const Offset(30, 0));
          final f2 = await tester.startGesture(pic.center + const Offset(30, 0));
          await tester.pump(const Duration(milliseconds: 40));
          await f1.up();
          await f2.up();
          await tester.pump(const Duration(milliseconds: 16));
          expect(hostHarness.ofKind('move'), isEmpty);
          final rightClicks = hostHarness.ofKind('click');
          expect(rightClicks.length, 2);
          expect(
            rightClicks.every(
              (e) => e['button'] == 2 && e['atPointer'] == true,
            ),
            isTrue,
          );

          await tester.pumpWidget(const SizedBox());
        },
      );

      testWidgets(
        'captured external mouse in host mouse mode emits unbounded move-relative and atPointer clicks/wheel',
        (tester) async {
          final h = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: false,
            drawCursorLocally: false,
            immersiveMouse: true,
            mouseSensitivity: 1.5,
            capabilities: const {
              'mouse': 'Logitech G Pro',
              'mice': [
                {'id': 'mouse-1', 'name': 'Logitech G Pro'},
              ],
              'pointerCaptured': false,
            },
          );
          // Host cursor mode must NOT force local cursor even with immersive mouse ON.
          expect(
            find.byKey(const ValueKey('local-cursor-overlay')),
            findsNothing,
          );
          expect(h.captureCalls, contains(true));
          // Only an OS confirmation may announce a locked mouse.
          expect(find.byKey(_captureHint), findsNothing);

          await h.nativeSessionEvent('pointerCaptureChanged', true);
          expect(find.byKey(_captureHint), findsOneWidget);

          h.inputs.clear();
          final width = h.pictureRect.width;
          for (var i = 0; i < 40; i++) {
            await h.nativeSessionEvent('capturedPointer', {
              'dx': width * 0.06,
              'dy': 0.0,
            });
          }
          final rel = h.ofKind('move-relative');
          expect(h.ofKind('move'), isEmpty);
          expect(rel.length, 40);
          final sumDx = rel.fold<int>(
            0,
            (acc, e) => acc + (e['dx'] as num).toInt(),
          );
          // 40 * (width * 0.06) * 1.5 sensitivity.
          expect(sumDx, closeTo((40 * width * 0.06 * 1.5).round(), 5));

          // Reverse deltas.
          h.inputs.clear();
          for (var i = 0; i < 3; i++) {
            await h.nativeSessionEvent('capturedPointer', {
              'dx': -width * 0.06,
              'dy': 0.0,
            });
          }
          final rev = h.ofKind('move-relative');
          expect(rev.length, 3);
          expect(rev.every((e) => (e['dx'] as num) < 0), isTrue);

          // Captured button + wheel use atPointer:true without warping cursor.
          h.inputs.clear();
          await h.nativeSessionEvent('capturedPointer', {
            'button': 0,
            'down': true,
            'vscroll': 1.0,
          });
          await h.nativeSessionEvent('capturedPointer', {
            'button': 0,
            'down': false,
          });
          expect(h.ofKind('move'), isEmpty);
          final clicks = h.ofKind('click');
          expect(clicks.length, 2);
          expect(clicks.every((e) => e['atPointer'] == true), isTrue);
          final wheels = h.ofKind('wheel');
          expect(wheels.length, 1);
          expect(wheels.single['atPointer'], isTrue);

          await tester.pumpWidget(const SizedBox());
        },
      );

      testWidgets(
        'virtual cursor ball emits unbounded move-relative in host mouse mode',
        (tester) async {
          final h = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: false,
            drawCursorLocally: false,
            virtualKeysVisible: true,
          );
          final ball = find.byType(ORPadCursor);
          expect(ball, findsOneWidget);
          final origin = tester.getCenter(ball);
          final pic = h.pictureRect;
          final span = (pic.right - origin.dx) * 0.85;
          expect(span, greaterThan(20));

          h.inputs.clear();
          final count = (pic.width * 2.4 / span).ceil();
          for (var n = 0; n < count; n++) {
            final finger = await tester.startGesture(origin);
            await tester.pump(const Duration(milliseconds: 16));
            for (var step = 0; step < 4; step++) {
              await finger.moveBy(Offset(span / 4, 0));
              await tester.pump(const Duration(milliseconds: 16));
            }
            await finger.up();
            await tester.pump(const Duration(milliseconds: 16));
          }

          final rel = h.ofKind('move-relative');
          expect(h.ofKind('move'), isEmpty);
          expect(rel.length, count * 4);
          expect(rel.every((e) => (e['dx'] as num) > 0), isTrue);

          // Tapping the cursor ball sends click(atPointer:true) without absolute move.
          h.inputs.clear();
          await tester.tap(ball);
          await tester.pump(const Duration(milliseconds: 16));
          expect(h.ofKind('move'), isEmpty);
          final clicks = h.ofKind('click');
          expect(clicks.length, 2);
          expect(clicks.every((e) => e['atPointer'] == true), isTrue);

          await tester.pumpWidget(const SizedBox());
        },
      );

      testWidgets(
        'transient pointer hints, manual release, overlays, background and disconnect',
        (tester) async {
          final h = await _pumpMobileSession(
            tester,
            platform: platform,
            touchMode: false,
            drawCursorLocally: false,
            viewportSize: const Size(852, 393),
            capabilities: const {
              'mouse': 'Bluetooth Mouse',
              'pointerCaptured': false,
            },
          );
          final hint = find.byKey(_captureHint);
          expect(hint, findsNothing);
          await h.nativeSessionEvent('pointerCaptureChanged', true, elapsed: Duration.zero);
          expect(find.text('Mouse locked'), findsOneWidget);
          expect(hint.hitTestable(), findsNothing);
          expect(tester.getSize(hint).height, lessThanOrEqualTo(30));
          h.captureCalls.clear();
          await tester.pump(const Duration(seconds: 1));
          // Duplicate acknowledgments must not restart the two-second timer.
          await h.nativeSessionEvent('pointerCaptureChanged', true, elapsed: Duration.zero);
          await tester.pump(const Duration(milliseconds: 999));
          expect(hint, findsOneWidget);
          await tester.pump(const Duration(milliseconds: 1));
          expect(hint, findsNothing);
          expect(h.captureCalls, isEmpty);

          // A mouse without a keyboard can still be unlocked from Operations.
          h.inputs.clear();
          await h.nativeSessionEvent('capturedPointer', {'button': 0, 'down': true});
          expect(h.ofKind('click').single['down'], isTrue);
          h.inputs.clear();
          await h.openMousePanel();
          expect(h.captureCalls, contains(false));
          expect(h.ofKind('release'), isNotEmpty);
          await tester.tap(find.text('Unlock mouse'));
          await tester.pumpAndSettle();
          expect(find.text('Mouse unlocked'), findsOneWidget);
          expect(find.text('Resume mouse lock'), findsOneWidget);
          h.captureCalls.clear();
          await h.toggleOperations();
          await tester.pump(const Duration(seconds: 2));
          expect(hint, findsNothing);
          expect(h.captureCalls, isNot(contains(true)));

          await h.openMousePanel();
          await tester.tap(find.text('Resume mouse lock'));
          await tester.pumpAndSettle();
          await h.toggleOperations();
          expect(h.captureCalls, contains(true));
          expect(hint, findsNothing);
          await h.nativeSessionEvent('pointerCaptureChanged', true);
          expect(find.text('Mouse locked'), findsOneWidget);

          // Ctrl+Alt+Enter toggles capture off and back on.
          h.captureCalls.clear();
          h.inputs.clear();
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(h.captureCalls, contains(false));
          expect(h.ofKind('release'), isNotEmpty);
          expect(find.text('Mouse unlocked'), findsOneWidget);
          await tester.pump(const Duration(seconds: 2));
          expect(hint, findsNothing);

          h.captureCalls.clear();
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(h.captureCalls, contains(true));
          await h.nativeSessionEvent('pointerCaptureChanged', true);

          // Opening Operations panel releases capture; closing restores it.
          h.captureCalls.clear();
          await h.toggleOperations();
          expect(h.captureCalls, contains(false));

          // Close panel via dock tune button -> capture restored.
          h.captureCalls.clear();
          await h.toggleOperations();
          expect(h.captureCalls, contains(true));
          await h.nativeSessionEvent('pointerCaptureChanged', true);
          expect(hint, findsNothing);

          // App background releases capture & input; resume restores capture.
          h.captureCalls.clear();
          h.inputs.clear();
          for (final state in const [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
            await tester.pump();
          }
          expect(h.captureCalls, contains(false));
          expect(h.ofKind('release'), isNotEmpty);

          h.captureCalls.clear();
          for (final state in const [
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
            await tester.pump();
          }
          expect(h.captureCalls, contains(true));
          await h.nativeSessionEvent('pointerCaptureChanged', true);
          expect(hint, findsNothing);

          // Switching to view-only mode releases capture.
          await h.toggleOperations();
          h.captureCalls.clear();
          await tester.tap(find.text('View only'));
          await tester.pumpAndSettle();
          // Closing panel while in view-only must NOT re-capture.
          await h.toggleOperations();
          expect(h.captureCalls, isNot(contains(true)));

          // Leaving view-only restores capture.
          await h.toggleOperations();
          await tester.tap(find.text('View only'));
          await tester.pumpAndSettle();
          h.captureCalls.clear();
          await h.toggleOperations();
          expect(h.captureCalls, contains(true));
          await h.nativeSessionEvent('pointerCaptureChanged', true);

          // Session disconnect releases capture.
          h.captureCalls.clear();
          h.inputs.clear();
          await h.viewerEvent({'kind': 'ended'});
          await tester.pump();
          expect(h.captureCalls, contains(false));
          expect(h.ofKind('release'), isNotEmpty);

          await tester.pumpWidget(const SizedBox());
        },
      );
    });
  }

  testWidgets('an unnamed mouse still has a release action after the tablet hint expires', (tester) async {
    final h = await _pumpMobileSession(
      tester,
      platform: TargetPlatform.android,
      touchMode: false,
      drawCursorLocally: false,
      capabilities: const {'keyboard': 'Physical keyboard'},
    );
    await h.nativeSessionEvent('pointerCaptureChanged', true);
    expect(find.text('Mouse locked'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await h.nativeSessionEvent('peripheralsChanged', {
      'keyboard': 'Physical keyboard',
      'pointerCaptured': true,
    });
    expect(find.byKey(_captureHint), findsNothing);
    expect(find.textContaining('Physical keyboard'), findsNothing);
    await h.openMousePanel();
    expect(find.byKey(const ValueKey('peripherals-mouse-empty')), findsNothing);
    expect(find.text('Unlock mouse'), findsOneWidget);
    await tester.tap(find.text('Unlock mouse'));
    await tester.pumpAndSettle();
    expect(find.text('Resume mouse lock'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'iOS: unconfirmed pointer lock never shows locked status and keeps uncaptured mouse working',
    (tester) async {
      final h = await _pumpMobileSession(
        tester,
        platform: TargetPlatform.iOS,
        touchMode: false,
        drawCursorLocally: false,
        immersiveMouse: true,
        viewportSize: const Size(1180, 820),
        capabilities: const {
          'mouse': 'Magic Mouse',
          'mice': [
            {'id': 'gcmouse-0', 'name': 'Magic Mouse'},
          ],
          'pointerCaptured': false,
        },
      );

      // Flutter requested capture, but iOS did NOT confirm pointer lock
      // (e.g. Split View / iPhone where UIPointerLockState.isLocked == false).
      expect(h.captureCalls, contains(true));
      expect(find.byKey(_captureHint), findsNothing);

      // Uncaptured hover still works because platformCaptured is truthfully false.
      h.inputs.clear();
      final pic = h.pictureRect;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(
        location: Offset(pic.left + pic.width * 0.3, pic.center.dy),
      );
      await tester.pump();
      await mouse.moveTo(Offset(pic.left + pic.width * 0.6, pic.center.dy));
      await tester.pump();
      expect(h.ofKind('move'), isNotEmpty);
      await mouse.removePointer();

      await h.openMousePanel();
      expect(find.text('Magic Mouse'), findsOneWidget);
      expect(find.text('Not locked'), findsOneWidget);
      expect(find.text('Locked to screen'), findsNothing);
      expect(find.text('Unlock mouse'), findsNothing);

      // Close Operations panel, then simulate iOS actually granting pointer lock.
      await h.toggleOperations();
      await h.nativeSessionEvent('pointerCaptureChanged', true);
      expect(find.byKey(_captureHint), findsOneWidget);

      await h.openMousePanel();
      expect(find.text('Locked to screen'), findsOneWidget);
      expect(find.text('Unlock mouse'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );
}
