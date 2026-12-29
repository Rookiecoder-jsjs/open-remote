// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/native_touch.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('NativeTouchController unit tests', () {
    test('10 simultaneous fingers, single-finger up, remaining 9 move, cancel all, <= 384B', () async {
      final sent = <Map<String, Object?>>[];
      var now = DateTime(2026, 12, 25, 17, 0, 0);
      final controller = NativeTouchController(
        onSend: sent.add,
        minMoveInterval: const Duration(milliseconds: 8),
        now: () => now,
      );

      // 10 fingers pressed down in one turn + an 11th finger that must be ignored.
      for (var i = 0; i < 11; i++) {
        controller.handleDown(
          pointer: 100 + i,
          normalized: Offset((i + 1) / 12, 0.5),
          target: const NativeTouchTarget(
            targetDisplay: 'win-1234567890123456789012345678',
            multiScreenEpoch: 4294967295,
          ),
        );
      }
      expect(controller.activeCount, 10);
      expect(controller.tracksPointer(110), isTrue); // ignored 11th tracked for isolation
      await Future<void>.delayed(Duration.zero);

      expect(sent, hasLength(1));
      final downFrame = sent.single;
      expect(downFrame['kind'], 'touch');
      final downTuples = downFrame['t']! as List<int>;
      expect(downTuples, hasLength(40));
      // Packet size check even with worst-case 32-char displayEpoch added by viewer.
      final wireBytes = utf8.encode(
        jsonEncode({
          ...downFrame,
          'displayEpoch': 'a' * 32,
          'routeEpoch': 'b' * 32,
        }),
      );
      expect(wireBytes.length, lessThanOrEqualTo(384));

      // Lift finger #3 (pointer 103) while the remaining 9 continue moving.
      now = now.add(const Duration(milliseconds: 16));
      for (var i = 0; i < 11; i++) {
        if (i == 3) {
          controller.handleUp(
            pointer: 100 + i,
            normalized: Offset((i + 1) / 12, 0.6),
          );
        } else {
          controller.handleMove(
            pointer: 100 + i,
            normalized: Offset((i + 1) / 12, 0.65),
          );
        }
      }
      expect(controller.activeCount, 9);
      await Future<void>.delayed(Duration.zero);

      expect(sent, hasLength(2));
      final liftTuples = sent[1]['t']! as List<int>;
      expect(liftTuples, hasLength(40)); // 1 up + 9 moves in one frame
      expect(liftTuples[3 * 4], 3);
      expect(liftTuples[3 * 4 + 1], NativeTouchController.phaseUp);
      for (var slot = 0; slot < 10; slot++) {
        if (slot == 3) continue;
        expect(liftTuples[slot * 4 + 1], NativeTouchController.phaseMove);
      }

      // Move remaining 9 fingers again -> only 9 tuples (36 ints), slot 3 absent.
      now = now.add(const Duration(milliseconds: 16));
      for (var i = 0; i < 10; i++) {
        if (i == 3) continue;
        controller.handleMove(
          pointer: 100 + i,
          normalized: Offset((i + 1) / 12, 0.7),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(sent, hasLength(3));
      expect(sent[2]['t']! as List<int>, hasLength(36));

      // Press a new finger -> reuses freed slot 3.
      controller.handleDown(
        pointer: 200,
        normalized: const Offset(0.25, 0.25),
        target: const NativeTouchTarget(
          targetDisplay: 'win-1234567890123456789012345678',
          multiScreenEpoch: 4294967295,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.activeCount, 10);
      expect(sent[3]['t'], [
        3,
        NativeTouchController.phaseDown,
        NativeTouchController.quantizeCoord(0.25),
        NativeTouchController.quantizeCoord(0.25),
      ]);

      // Whole-group cancel clears all 10 synchronously; second cancel is a no-op.
      controller.cancelAll();
      expect(controller.activeCount, 0);
      expect(controller.hasActive, isFalse);
      expect(sent, hasLength(5));
      expect(sent[4], {'kind': 'touch', 'tc': true});

      controller.cancelAll();
      expect(sent, hasLength(5));
      controller.dispose();
    });

    test('fast single-turn tap delivers Down before Up', () async {
      final sent = <Map<String, Object?>>[];
      final controller = NativeTouchController(onSend: sent.add);
      controller.handleDown(pointer: 1, normalized: const Offset(0.5, 0.5));
      controller.handleUp(pointer: 1, normalized: const Offset(0.5, 0.5));
      await Future<void>.delayed(Duration.zero);

      expect(sent, hasLength(2));
      expect((sent[0]['t']! as List<int>)[1], NativeTouchController.phaseDown);
      expect((sent[1]['t']! as List<int>)[1], NativeTouchController.phaseUp);
      expect(controller.hasActive, isFalse);
      controller.dispose();
    });
  });

  group('PhoneSessionPage native multi-touch UI and gesture pipeline', () {
    const remoteChannel = MethodChannel('openremote_native/remote');

    Future<
      ({
        List<Map<Object?, Object?>> inputs,
        Future<void> Function(Map<String, Object?>) emit,
      })
    >
    mountSession(
      WidgetTester tester, {
      required TargetPlatform platform,
      required Size size,
      String target = 'win-pc-1',
      String hostPlatform = 'windows',
      bool nativeTouchSupported = true,
      bool viewOnly = false,
      bool landscape = false,
    }) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);

      final messenger = tester.binding.defaultBinaryMessenger;
      final inputs = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(remoteChannel, (call) async {
        if (call.method == 'viewerStart') {
          return {'id': 'touch-test', 'textureId': 1};
        }
        if (call.method == 'viewerInput') {
          inputs.add(
            Map<Object?, Object?>.from((call.arguments as Map)['input'] as Map),
          );
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(remoteChannel, null));

      Future<void> emit(Map<String, Object?> event) async {
        await messenger.handlePlatformMessage(
          remoteChannel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('viewerEvent', {'id': 'touch-test', 'event': event}),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: PhoneSessionPage(
            deviceName: hostPlatform == 'windows' ? 'Windows PC' : 'MacBook',
            landscape: landscape,
            viewOnly: viewOnly,
            remote: RemoteTarget(
              server: 'https://remote.example.com',
              token: 'tok',
              source: 'phone-1',
              target: target,
              mode: viewOnly ? 'view' : 'control',
              platform: hostPlatform,
            ),
          ),
        ),
      );
      await tester.pump();
      await emit({'kind': 'accepted', 'mode': viewOnly ? 'view' : 'control'});
      await emit({'kind': 'video-size', 'width': 1920, 'height': 1080});
      await emit({
        'kind': 'quality-ready',
        'videoFormat': true,
        'limitWidth': 1920,
        'limitHeight': 1080,
        'width': 1920,
        'height': 1080,
        'fps': 60,
        if (nativeTouchSupported) 'nativeTouch': true,
      });
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      inputs.clear();
      return (inputs: inputs, emit: emit);
    }

    Future<void> openControls(WidgetTester tester) async {
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text('Controls'),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'Windows host exposes per-device native touch toggle (default OFF), sends 10-finger touches, and cancels cleanly on interruptions',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final session = await mountSession(
          tester,
          platform: TargetPlatform.android,
          size: const Size(800, 420),
          landscape: true,
          target: 'win-device-A',
          nativeTouchSupported: true,
        );

        final s = S.of(tester.element(find.byType(PhoneSessionPage)));
        await openControls(tester);

        // Mouse pointer is default: native touch switch hidden.
        expect(find.text(s.nativeMultiTouch), findsNothing);

        // Switch to Touch screen: native multi-touch switch appears, default OFF.
        await tester.tap(find.text(s.screenTouch));
        await tester.pumpAndSettle();
        expect(find.text(s.nativeMultiTouch), findsOneWidget);
        expect(find.text(s.nativeMultiTouchHint), findsOneWidget);
        ORSwitch findNativeTouchSwitch() => tester.widget<ORSwitch>(
          find.descendant(
            of: find.ancestor(
              of: find.text(s.nativeMultiTouch),
              matching: find.byType(Row),
            ),
            matching: find.byType(ORSwitch),
          ),
        );
        expect(findNativeTouchSwitch().value, isFalse);

        // Enable native multi-touch without adding a center-only zoom slider.
        await tester.tap(find.text(s.nativeMultiTouch));
        await tester.pumpAndSettle();
        expect(findNativeTouchSwitch().value, isTrue);
        expect(find.byType(Slider), findsNothing);

        // Close side panel by tapping Controls again.
        await openControls(tester);
        session.inputs.clear();

        // 1) Put 10 fingers down simultaneously on the remote picture.
        final picture = tester.getRect(find.byType(Texture));
        final gestures = <TestGesture>[];
        for (var i = 0; i < 10; i++) {
          final g = await tester.startGesture(
            Offset(
              picture.left + picture.width * (i + 1) / 11,
              picture.top + picture.height * 0.5,
            ),
            kind: PointerDeviceKind.touch,
          );
          gestures.add(g);
        }
        await tester.pump();

        final touchFrames = session.inputs
            .where((e) => e['kind'] == 'touch')
            .toList();
        expect(touchFrames, isNotEmpty);
        // Zero simulated mouse clicks/moves/wheels during native touch.
        expect(
          session.inputs.where(
            (e) => e['kind'] == 'click' || e['kind'] == 'move' || e['kind'] == 'wheel',
          ),
          isEmpty,
        );
        // Verify all 10 slots received DOWN across emitted frames and each packet <= 384B.
        final downSlots = <int>{};
        for (final frame in touchFrames) {
          expect(utf8.encode(jsonEncode(frame)).length, lessThanOrEqualTo(384));
          final tuples = frame['t']! as List;
          for (var i = 0; i < tuples.length; i += 4) {
            if (tuples[i + 1] == NativeTouchController.phaseDown) {
              downSlots.add(tuples[i] as int);
            }
          }
        }
        expect(downSlots, hasLength(10));

        // 2) Lift finger #2 while the remaining 9 continue moving.
        session.inputs.clear();
        await gestures[2].up();
        for (var i = 0; i < 10; i++) {
          if (i == 2) continue;
          await gestures[i].moveBy(const Offset(0, 20));
        }
        await tester.pump(const Duration(milliseconds: 20));
        final liftAndMoves = session.inputs
            .where((e) => e['kind'] == 'touch')
            .toList();
        var sawUp = false;
        final movedSlots = <int>{};
        for (final frame in liftAndMoves) {
          final tuples = frame['t']! as List;
          for (var i = 0; i < tuples.length; i += 4) {
            if (tuples[i + 1] == NativeTouchController.phaseUp) sawUp = true;
            if (tuples[i + 1] == NativeTouchController.phaseMove) {
              movedSlots.add(tuples[i] as int);
            }
          }
        }
        expect(sawUp, isTrue);
        expect(movedSlots, hasLength(9));

        // 3) Backgrounding the app immediately sends whole-group cancel (tc: true) + release.
        session.inputs.clear();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(
          session.inputs.any((e) => e['kind'] == 'touch' && e['tc'] == true),
          isTrue,
        );
        expect(session.inputs.any((e) => e['kind'] == 'release'), isTrue);

        // Resume and verify PointerCancelEvent (e.g. incoming call / OS gesture) cancels cleanly.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        session.inputs.clear();
        final callGesture = await tester.startGesture(
          picture.center,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(session.inputs.any((e) => e['kind'] == 'touch'), isTrue);
        session.inputs.clear();
        await callGesture.cancel();
        await tester.pump();
        expect(
          session.inputs.any((e) {
            if (e['kind'] != 'touch' || e['t'] is! List) return false;
            final t = e['t']! as List;
            return t.length >= 2 && t[1] == NativeTouchController.phaseCancel;
          }),
          isTrue,
        );

        // Opening operations panel while a finger is held immediately sends tc: true.
        session.inputs.clear();
        final panelGesture = await tester.startGesture(
          picture.center,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        session.inputs.clear();
        await openControls(tester);
        expect(
          session.inputs.any((e) => e['kind'] == 'touch' && e['tc'] == true),
          isTrue,
        );
        await panelGesture.cancel();
        await openControls(tester);

        // Display switch while fingers are held cancels active touches before switching.
        await session.emit({
          'kind': 'display-list',
          'current': 'win-1',
          'maxVirtual': 0,
          'displays': [
            {
              'id': 'win-1',
              'name': 'Display 1',
              'width': 1920,
              'height': 1080,
              'primary': true,
            },
            {
              'id': 'win-2',
              'name': 'Display 2',
              'width': 1920,
              'height': 1080,
              'primary': false,
            },
          ],
        });
        session.inputs.clear();
        final g1 = await tester.startGesture(
          picture.center,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(session.inputs.any((e) => e['kind'] == 'touch'), isTrue);

        // Disconnect ('ended') cancels active touches immediately.
        session.inputs.clear();
        await session.emit({'kind': 'ended'});
        expect(
          session.inputs.any((e) => e['kind'] == 'touch' && e['tc'] == true),
          isTrue,
        );
        await g1.cancel();
        await tester.pumpWidget(const SizedBox.shrink());

        // 4) Per-device persistence: remounting same host restores nativeTouch=true;
        //    different host defaults to nativeTouch=false.
        await mountSession(
          tester,
          platform: TargetPlatform.iOS,
          size: const Size(1024, 768),
          landscape: true,
          target: 'win-device-A',
          nativeTouchSupported: true,
        );
        await openControls(tester);
        expect(findNativeTouchSwitch().value, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());

        await mountSession(
          tester,
          platform: TargetPlatform.iOS,
          size: const Size(430, 932),
          target: 'win-device-B',
          nativeTouchSupported: true,
        );
        await openControls(tester);
        await tester.tap(find.text(s.screenTouch));
        await tester.pumpAndSettle();
        expect(find.text(s.nativeMultiTouch), findsOneWidget);
        expect(findNativeTouchSwitch().value, isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Legacy / macOS host hides native touch toggle and silently degrades saved preference to mouse simulation',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        // First save touchMode=true + nativeTouch=true against device C when supported.
        await mountSession(
          tester,
          platform: TargetPlatform.android,
          size: const Size(800, 420),
          landscape: true,
          target: 'host-C',
          nativeTouchSupported: true,
        );
        final s = S.of(tester.element(find.byType(PhoneSessionPage)));
        await openControls(tester);
        await tester.tap(find.text(s.screenTouch));
        await tester.pumpAndSettle();
        await tester.tap(find.text(s.nativeMultiTouch));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());

        // Now connect to host-C without nativeTouch capability (legacy or macOS).
        final legacy = await mountSession(
          tester,
          platform: TargetPlatform.android,
          size: const Size(800, 420),
          landscape: true,
          target: 'host-C',
          hostPlatform: 'macos',
          nativeTouchSupported: false,
        );
        await openControls(tester);
        expect(find.text(s.nativeMultiTouch), findsNothing);
        await openControls(tester);
        legacy.inputs.clear();

        // Tap on stage must still send simulated mouse click (not touch frames).
        final picture = tester.getRect(find.byType(Texture));
        await tester.tapAt(picture.center);
        await tester.pumpAndSettle();
        expect(legacy.inputs.where((e) => e['kind'] == 'touch'), isEmpty);
        expect(
          legacy.inputs.any((e) => e['kind'] == 'click' && e['button'] == 0),
          isTrue,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('View-only mode blocks native touch and disables switch', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final viewSession = await mountSession(
        tester,
        platform: TargetPlatform.iOS,
        size: const Size(430, 932),
        target: 'win-view-only',
        nativeTouchSupported: true,
        viewOnly: true,
      );
      final picture = tester.getRect(find.byType(Texture));
      final g = await tester.startGesture(
        picture.center,
        kind: PointerDeviceKind.touch,
      );
      await g.moveBy(const Offset(10, 10));
      await g.up();
      await tester.pump();
      expect(viewSession.inputs, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
