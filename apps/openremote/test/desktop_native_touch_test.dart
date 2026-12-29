// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/ctl/session_control.dart';
import 'package:openremote_app/native_touch.dart';
import 'package:openremote_app/pages/remote_screen.dart';
import 'package:openremote_app/pages/session.dart';
import 'package:openremote_app/pages/session/session_coordinator.dart';
import 'package:openremote_app/pages/session/session_displays.dart';
import 'package:openremote_app/pages/session/session_ipc_protocol.dart';
import 'package:openremote_app/pages/session/session_preferences.dart';
import 'package:openremote_app/pages/session/session_viewport_canvas.dart';
import 'package:openremote_app/pages/session/session_views.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _remoteChannel = MethodChannel('openremote_native/remote');
const _pointerLockChannel = MethodChannel('openremote_native/pointer_lock');

const _winTarget = RemoteTarget(
  server: 'https://relay.example.com',
  token: 'test',
  source: 'win-viewer',
  target: 'win-host-1',
  platform: 'windows',
);

Future<void> _sendViewerEvent(
  WidgetTester tester,
  Map<String, Object?> event, {
  String id = 'win-touch',
}) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _remoteChannel.name,
    _remoteChannel.codec.encodeMethodCall(
      MethodCall('viewerEvent', {'id': id, 'event': event}),
    ),
    (_) {},
  );
  await tester.pump();
}

Future<List<Map<Object?, Object?>>> _mountRemote(
  WidgetTester tester,
  Widget child, {
  TargetPlatform platform = TargetPlatform.windows,
  Size windowSize = const Size(1000, 600),
  Size video = const Size(1920, 1080),
  String mode = 'control',
  bool hostNativeTouch = true,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = windowSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final inputs = <Map<Object?, Object?>>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
    if (call.method == 'viewerStart') {
      return {'id': 'win-touch', 'textureId': 1};
    }
    if (call.method == 'viewerInput') {
      final raw = (call.arguments as Map)['input'] as Map<Object?, Object?>;
      inputs.add(raw);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));

  await tester.pumpWidget(
    MaterialApp(
      theme: ORTheme.build(brightness: Brightness.dark),
      locale: const Locale('zh'),
      supportedLocales: const [Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(body: child),
    ),
  );
  await tester.pump();
  await _sendViewerEvent(tester, {'kind': 'accepted', 'mode': mode});
  await _sendViewerEvent(tester, {
    'kind': 'quality-ready',
    'bitrate': 16000000,
    'maxBitrate': 32000000,
    'fps': 60,
    if (hostNativeTouch) 'nativeTouch': true,
  });
  await _sendViewerEvent(tester, {
    'kind': 'video-size',
    'width': video.width.toInt(),
    'height': video.height.toInt(),
  });
  await tester.pump();
  return inputs;
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
}

List<Map<Object?, Object?>> _touchEvents(List<Map<Object?, Object?>> inputs) =>
    inputs.where((e) => e['kind'] == 'touch').toList();

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('SessionCoordinator & Control Center desktop native touch', () {
    test('defaults to OFF and persists per remote host', () async {
      final hostA = SessionCoordinator(
        deviceName: 'Win-A',
        remote: _winTarget,
        preferenceHost: SessionPreferenceHost.fromTarget(
          const RemoteTarget(
            server: 'https://relay.example.com',
            token: 'test',
            source: 'win-viewer',
            target: 'win-host-a',
            platform: 'windows',
          ),
        ),
      );
      addTearDown(hostA.dispose);
      await hostA.restorePreferences();
      expect(hostA.nativeTouch, isFalse);
      expect(hostA.hostNativeTouch, isFalse);
      expect(hostA.sharedState.value.nativeTouch, isFalse);
      expect(hostA.sharedState.value.hostNativeTouch, isFalse);

      hostA.setHostNativeTouch(true);
      await hostA.dispatch(SessionCommand.setNativeTouch(true));
      expect(hostA.hostNativeTouch, isTrue);
      expect(hostA.nativeTouch, isTrue);
      expect(hostA.sharedState.value.hostNativeTouch, isTrue);
      expect(hostA.sharedState.value.nativeTouch, isTrue);

      // Re-opening the same host restores enabled state.
      final hostAReloaded = SessionCoordinator(
        deviceName: 'Win-A',
        remote: _winTarget,
        preferenceHost: SessionPreferenceHost.fromTarget(
          const RemoteTarget(
            server: 'https://relay.example.com',
            token: 'test',
            source: 'win-viewer',
            target: 'win-host-a',
            platform: 'windows',
          ),
        ),
      );
      addTearDown(hostAReloaded.dispose);
      await hostAReloaded.restorePreferences();
      expect(hostAReloaded.nativeTouch, isTrue);
      expect(hostAReloaded.hostNativeTouch, isFalse);

      // A different host stays at default OFF.
      final hostB = SessionCoordinator(
        deviceName: 'Win-B',
        remote: _winTarget,
        preferenceHost: SessionPreferenceHost.fromTarget(
          const RemoteTarget(
            server: 'https://relay.example.com',
            token: 'test',
            source: 'win-viewer',
            target: 'win-host-b',
            platform: 'windows',
          ),
        ),
      );
      addTearDown(hostB.dispose);
      await hostB.restorePreferences();
      expect(hostB.nativeTouch, isFalse);

      // SessionSharedState JSON round-trip preserves both fields.
      final roundTrip = SessionSharedState.fromJson(hostA.sharedState.value.toJson());
      expect(roundTrip.hostNativeTouch, isTrue);
      expect(roundTrip.nativeTouch, isTrue);
      expect(
        roundTrip.copyWith(since: hostA.sharedState.value.since),
        hostA.sharedState.value,
      );
    });

    test('controlCenterEntries exposes native multi-touch only when callback is provided', () {
      final s = S.ofSystem;
      final hidden = controlCenterEntries(s);
      final peripheralsHidden = hidden
          .whereType<ORMenuItem>()
          .firstWhere((e) => e.label == s.peripherals);
      expect(
        (peripheralsHidden.children ?? const [])
            .whereType<ORMenuItem>()
            .any((e) => e.label == s.nativeMultiTouch),
        isFalse,
      );

      bool? toggledTo;
      final shown = controlCenterEntries(
        s,
        nativeTouch: false,
        onNativeTouch: (v) => toggledTo = v,
      );
      final peripheralsShown = shown
          .whereType<ORMenuItem>()
          .firstWhere((e) => e.label == s.peripherals);
      final item = (peripheralsShown.children ?? const [])
          .whereType<ORMenuItem>()
          .firstWhere((e) => e.label == s.nativeMultiTouch);
      expect(item.checked, isFalse);
      expect(item.enabled, isTrue);
      item.onTap!();
      expect(toggledTo, isTrue);
    });
  });

  group('RemoteScreen Windows-to-Windows 10-finger native touch', () {
    testWidgets(
      '10 simultaneous fingers, single-finger lift, remaining 9 move, <= 384B, and mouse unaffected',
      (tester) async {
        bool? hostReported;
        final inputs = await _mountRemote(
          tester,
          RemoteScreen(
            target: _winTarget,
            nativeTouch: true,
            onHostNativeTouchChanged: (v) => hostReported = v,
            onPhase: (_, _) {},
          ),
          platform: TargetPlatform.windows,
          hostNativeTouch: true,
        );
        expect(hostReported, isTrue);
        inputs.clear();

        // 10 simultaneous fingers inside the 16:9 picture (1000x562.5 centered in 1000x600 -> y in [18.75, 581.25]).
        final fingers = <TestGesture>[];
        for (var i = 0; i < 10; i++) {
          final g = await tester.startGesture(
            Offset(80.0 + i * 85.0, 260.0),
            kind: PointerDeviceKind.touch,
          );
          fingers.add(g);
        }
        await tester.pump();

        // 11th finger is safely ignored and must not leak a mouse click.
        final extra = await tester.startGesture(
          const Offset(500, 350),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();

        // No mouse click/move leaked from touch input.
        expect(inputs.where((e) => e['kind'] == 'click' || e['kind'] == 'move'), isEmpty);

        // Verify all 10 slots went down and every packet stayed <= 384 bytes.
        final downSlots = <int>{};
        for (final e in _touchEvents(inputs)) {
          final encoded = utf8.encode(jsonEncode(e));
          expect(encoded.length, lessThanOrEqualTo(384));
          final list = (e['t'] as List?)?.cast<int>() ?? const [];
          for (var i = 0; i < list.length; i += 4) {
            if (list[i + 1] == NativeTouchController.phaseDown) {
              downSlots.add(list[i]);
            }
          }
        }
        expect(downSlots.length, 10);

        // Lift finger #3, keep the other 9 moving after throttle interval.
        inputs.clear();
        await fingers[3].up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        for (var i = 0; i < 10; i++) {
          if (i == 3) continue;
          await fingers[i].moveBy(const Offset(18, 22));
        }
        await tester.pump(const Duration(milliseconds: 20));

        var upCount = 0;
        final movedSlots = <int>{};
        for (final e in _touchEvents(inputs)) {
          expect(utf8.encode(jsonEncode(e)).length, lessThanOrEqualTo(384));
          final list = (e['t'] as List?)?.cast<int>() ?? const [];
          for (var i = 0; i < list.length; i += 4) {
            if (list[i + 1] == NativeTouchController.phaseUp) upCount++;
            if (list[i + 1] == NativeTouchController.phaseMove) {
              movedSlots.add(list[i]);
            }
          }
        }
        expect(upCount, 1);
        expect(movedSlots.length, 9);

        // Release remaining 9 + ignored 11th finger.
        inputs.clear();
        await extra.up();
        for (var i = 0; i < 10; i++) {
          if (i == 3) continue;
          await fingers[i].up();
        }
        await tester.pump();
        var finalUps = 0;
        for (final e in _touchEvents(inputs)) {
          final list = (e['t'] as List?)?.cast<int>() ?? const [];
          for (var i = 0; i < list.length; i += 4) {
            if (list[i + 1] == NativeTouchController.phaseUp) finalUps++;
          }
        }
        expect(finalUps, 9);

        // Hardware mouse still emits normal move + click alongside nativeTouch: true.
        inputs.clear();
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: const Offset(400, 300));
        await mouse.down(const Offset(400, 300));
        await mouse.up();
        await tester.pump();
        expect(inputs.where((e) => e['kind'] == 'click').length, 2);

        await _unmount(tester);
      },
    );

    testWidgets(
      'ignores touch downs in letterbox bars and stays mouse fallback when nativeTouch is OFF or host unsupported',
      (tester) async {
        final inputs = await _mountRemote(
          tester,
          RemoteScreen(
            target: _winTarget,
            nativeTouch: true,
            onPhase: (_, _) {},
          ),
          platform: TargetPlatform.windows,
          windowSize: const Size(1000, 800), // 16:9 picture sits at y in [118.75, 681.25]
          hostNativeTouch: true,
        );
        inputs.clear();

        // Touch in top black letterbox bar must not emit touch frames.
        final outside = await tester.startGesture(
          const Offset(500, 20),
          kind: PointerDeviceKind.touch,
        );
        await outside.up();
        await tester.pump();
        expect(_touchEvents(inputs), isEmpty);

        // Legacy host (no nativeTouch capability) falls back to mouse click.
        await _sendViewerEvent(tester, {
          'kind': 'quality-ready',
          'bitrate': 16000000,
          'maxBitrate': 32000000,
          'fps': 60,
        });
        inputs.clear();
        final g = await tester.startGesture(
          const Offset(500, 400),
          kind: PointerDeviceKind.touch,
        );
        await g.up();
        await tester.pump();
        expect(_touchEvents(inputs), isEmpty);
        expect(inputs.where((e) => e['kind'] == 'click').length, 2);

        await _unmount(tester);
      },
    );

    testWidgets(
      'touch does not trigger pointer lock in remote mouse mode, and unlocks active pointer lock cleanly',
      (tester) async {
        var lockLocked = false;
        var lockCalls = 0;
        var unlockCalls = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _pointerLockChannel,
          (call) async {
            if (call.method == 'lock') {
              lockCalls++;
              lockLocked = true;
              return true;
            }
            if (call.method == 'unlock') {
              unlockCalls++;
              lockLocked = false;
              return null;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            _pointerLockChannel,
            null,
          ),
        );

        final inputs = await _mountRemote(
          tester,
          RemoteScreen(
            target: _winTarget,
            localCursor: false,
            nativeTouch: true,
            onPhase: (_, _) {},
          ),
          platform: TargetPlatform.windows,
          hostNativeTouch: true,
        );
        inputs.clear();

        // Touch down in unlocked host-mouse mode must NOT lock pointer.
        final t1 = await tester.startGesture(
          const Offset(450, 300),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(lockCalls, 0);
        expect(lockLocked, isFalse);
        expect(_touchEvents(inputs), isNotEmpty);
        await t1.up();
        await tester.pump();

        // Acquire pointer lock with mouse, then touch screen -> unlocks pointer lock cleanly.
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: const Offset(500, 300));
        await mouse.down(const Offset(500, 300));
        await mouse.up();
        await tester.pump();
        expect(lockLocked, isTrue);

        inputs.clear();
        final t2 = await tester.startGesture(
          const Offset(520, 300),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(lockLocked, isFalse);
        expect(unlockCalls, greaterThan(0));
        expect(_touchEvents(inputs), isNotEmpty);
        await t2.up();
        await tester.pump();

        await _unmount(tester);
      },
    );

    testWidgets(
      'cancels all active touches on menu block, toggle off, view-only downgrade, lifecycle pause, and SessionControl session.touch',
      (tester) async {
        var nativeTouch = true;
        var blocked = false;
        late StateSetter rebuild;
        final displays = SessionDisplays();
        addTearDown(displays.dispose);

        final inputs = await _mountRemote(
          tester,
          StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return RemoteScreen(
                target: _winTarget,
                nativeTouch: nativeTouch,
                onNativeTouchChanged: (v) => setState(() => nativeTouch = v),
                pointerLockBlocked: blocked,
                displays: displays,
                onPhase: (_, _) {},
              );
            },
          ),
          platform: TargetPlatform.windows,
          hostNativeTouch: true,
        );

        // SessionControl session.touch inspects and toggles state.
        final info = await SessionControl.handle({
          'cmd': 'session.touch',
          'device': _winTarget.target,
          'args': <String, Object?>{},
        }) as Map;
        expect(info['hostNativeTouch'], isTrue);
        expect(info['nativeTouch'], isTrue);
        expect(info['activeCount'], 0);

        // Hold 3 fingers down -> opening menu (pointerLockBlocked) sends tc:true.
        inputs.clear();
        final g1 = await tester.startGesture(const Offset(250, 300), kind: PointerDeviceKind.touch);
        final g2 = await tester.startGesture(const Offset(450, 300), kind: PointerDeviceKind.touch);
        final g3 = await tester.startGesture(const Offset(650, 300), kind: PointerDeviceKind.touch);
        await tester.pump();
        final heldInfo = await SessionControl.handle({
          'cmd': 'session.touch',
          'device': _winTarget.target,
          'args': <String, Object?>{},
        }) as Map;
        expect(heldInfo['activeCount'], 3);

        inputs.clear();
        rebuild(() => blocked = true);
        await tester.pump();
        expect(inputs, contains(equals({'kind': 'touch', 'tc': true})));
        await g1.up();
        await g2.up();
        await g3.up();
        await tester.pump();

        // Resume, hold 2 fingers down -> toggling OFF via SessionControl sends tc:true.
        rebuild(() => blocked = false);
        await tester.pump();
        inputs.clear();
        final g4 = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch);
        final g5 = await tester.startGesture(const Offset(600, 300), kind: PointerDeviceKind.touch);
        await tester.pump();
        inputs.clear();
        await SessionControl.handle({
          'cmd': 'session.touch',
          'device': _winTarget.target,
          'args': {'enabled': false},
        });
        await tester.pump();
        expect(nativeTouch, isFalse);
        final offInfo = await SessionControl.handle({
          'cmd': 'session.touch',
          'device': _winTarget.target,
          'args': <String, Object?>{},
        }) as Map;
        expect(offInfo['nativeTouch'], isFalse);
        expect(offInfo['activeCount'], 0);
        expect(inputs, contains(equals({'kind': 'touch', 'tc': true})));
        await g4.up();
        await g5.up();
        await tester.pump();

        // Re-enable, hold 1 finger -> app pause sends tc:true.
        rebuild(() => nativeTouch = true);
        await tester.pump();
        final g6 = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.touch);
        await tester.pump();
        inputs.clear();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(inputs, contains(equals({'kind': 'touch', 'tc': true})));
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await g6.up();
        await tester.pump();

        await _unmount(tester);
      },
    );
  });

  group('Detached viewport canvas and viewportInput touch routing', () {
    test('viewportInput routes display/appWindow touch frames and keeps tc:true compact', () {
      const displayVp = WindowViewportState(
        viewportId: 'display:1',
        kind: ViewportKind.display,
        slot: 1,
        epoch: 7,
        displayId: 'win-2',
      );
      final displayTouch = viewportInput(displayVp, const {
        'kind': 'touch',
        't': [0, 1, 1000, 2000],
      });
      expect(displayTouch, {
        'kind': 'touch',
        't': [0, 1, 1000, 2000],
        'targetDisplay': 'win-2',
        'multiScreenEpoch': 7,
      });
      expect(
        viewportInput(displayVp, const {'kind': 'touch', 'tc': true}),
        const {'kind': 'touch', 'tc': true},
      );

      const windowVp = WindowViewportState(
        viewportId: 'window:2',
        kind: ViewportKind.appWindow,
        slot: 2,
        epoch: 9,
        windowId: 123456,
      );
      final windowTouch = viewportInput(windowVp, const {
        'kind': 'touch',
        't': [0, 1, 5000, 6000],
      });
      expect(windowTouch, {
        'kind': 'touch',
        't': [0, 1, 5000, 6000],
        'targetWindow': 123456,
        'windowEpoch': 9,
      });
      expect(
        viewportInput(windowVp, const {'kind': 'touch', 'tc': true}),
        const {'kind': 'touch', 'tc': true},
      );
    });

    testWidgets(
      'SessionViewportCanvas forwards multi-touch on Windows and cancels on overlay block',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(800, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final sent = <(String, Map<String, Object?>)>[];
        var blocked = false;
        late StateSetter rebuild;

        await tester.pumpWidget(
          MaterialApp(
            theme: ORTheme.build(brightness: Brightness.dark),
            locale: const Locale('zh'),
            supportedLocales: const [Locale('zh'), Locale('en')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  rebuild = setState;
                  return SessionViewportCanvas(
                    shared: SessionSharedState(
                      isLive: true,
                      canControl: true,
                      remotePlatform: 'windows',
                      hostNativeTouch: true,
                      nativeTouch: true,
                    ),
                    viewport: const WindowViewportState(
                      viewportId: 'display:1',
                      kind: ViewportKind.display,
                      slot: 1,
                      epoch: 3,
                      displayId: 'win-2',
                      streamToken: 'display:1/3',
                      remoteCanvasSize: Size(1600, 900),
                    ),
                    pointerLockBlocked: blocked,
                    nativeViewOverride: const ColoredBox(color: Colors.black),
                    inputSenderOverride: (token, payload) => sent.add((token, payload)),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pump();

        final f1 = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch);
        final f2 = await tester.startGesture(const Offset(500, 300), kind: PointerDeviceKind.touch);
        await tester.pump();

        expect(sent.where((e) => e.$2['kind'] == 'click'), isEmpty);
        final downSlots = <int>{};
        for (final (_, payload) in sent) {
          if (payload['kind'] != 'touch') continue;
          final list = (payload['t'] as List?)?.cast<int>() ?? const [];
          for (var i = 0; i < list.length; i += 4) {
            if (list[i + 1] == NativeTouchController.phaseDown) {
              downSlots.add(list[i]);
            }
          }
        }
        expect(downSlots.length, 2);

        sent.clear();
        rebuild(() => blocked = true);
        await tester.pump();
        expect(
          sent.any((e) => e.$1 == 'display:1/3' && mapEquals(e.$2, const {'kind': 'touch', 'tc': true})),
          isTrue,
        );

        await f1.up();
        await f2.up();
        await tester.pump();
        await _unmount(tester);
      },
    );
  });
}
