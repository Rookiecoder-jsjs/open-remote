// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/ctl/session_control.dart';
import 'package:openremote_app/pages/remote_screen.dart';
import 'package:openremote_app/pages/session/pointer_lock_session.dart';
import 'package:openremote_app/pages/session/session_ipc_protocol.dart';
import 'package:openremote_app/pages/session/session_viewport_canvas.dart';
import 'package:openremote_app/pages/session/session_views.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _remoteChannel = MethodChannel('openremote_native/remote');
const _pointerLockChannel = MethodChannel('openremote_native/pointer_lock');
const _target = RemoteTarget(
  server: 'https://relay.example.com',
  token: 'test',
  source: 'source',
  target: 'pc-host',
  platform: 'windows',
);

class _MockPointerLock {
  _MockPointerLock(this.tester);

  final WidgetTester tester;
  bool allowLock = true;
  bool locked = false;
  final calls = <(String, Map<Object?, Object?>?)>[];

  void install() {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _pointerLockChannel,
      (call) async {
        final args = (call.arguments as Map?)?.cast<Object?, Object?>();
        calls.add((call.method, args));
        switch (call.method) {
          case 'lock':
            if (!allowLock) return false;
            locked = true;
            return true;
          case 'unlock':
            locked = false;
            return null;
          case 'updateRect':
            return null;
        }
        return null;
      },
    );
  }

  Future<void> emit(Map<String, Object?> event) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      _pointerLockChannel.name,
      _pointerLockChannel.codec.encodeMethodCall(MethodCall('event', event)),
      (_) {},
    );
    await tester.pump();
  }

  void dispose() {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _pointerLockChannel,
      null,
    );
  }
}

Future<void> _sendViewerEvent(
  WidgetTester tester,
  Map<String, Object?> event,
) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _remoteChannel.name,
    _remoteChannel.codec.encodeMethodCall(
      MethodCall('viewerEvent', {'id': 'pc-mouse', 'event': event}),
    ),
    (_) {},
  );
  await tester.pump();
}

Future<List<Map<Object?, Object?>>> _mountRemote(
  WidgetTester tester,
  Widget child, {
  TargetPlatform platform = TargetPlatform.macOS,
  Size windowSize = const Size(1000, 600),
  Size video = const Size(1920, 1080),
  String mode = 'control',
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
      return {'id': 'pc-mouse', 'textureId': 1};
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

Future<void> _pressLockShortcut(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('PointerLockSession', () {
    test('cancels in-flight lock race and immediately releases native lock', () async {
      final lockCompleter = Completer<bool>();
      var unlockCalls = 0;
      final events = StreamController<Map<String, Object?>>.broadcast();
      final session = PointerLockSession(
        onStateChanged: () {},
        onMoveRelative: (_, _) {},
        requestLock: ({int? viewId, Rect? rect}) => lockCompleter.future,
        requestUnlock: ({int? viewId}) async {
          unlockCalls++;
        },
        events: events.stream,
        isSupported: () => true,
      );

      final pending = session.lock(rect: const Rect.fromLTWH(0, 0, 800, 600));
      expect(session.pending, isTrue);
      // Cancel before native lock resolves.
      session.unlock(reason: PointerLockReason.overlay);
      expect(session.pending, isFalse);
      expect(session.locked, isFalse);

      lockCompleter.complete(true);
      expect(await pending, isFalse);
      expect(session.locked, isFalse);
      expect(unlockCalls, greaterThanOrEqualTo(2));

      session.dispose();
      await events.close();
    });

    test('accumulates sub-pixel deltas, chunks large flicks, and filters by viewId', () async {
      final moves = <(int, int)>[];
      final events = StreamController<Map<String, Object?>>.broadcast();
      final session = PointerLockSession(
        onStateChanged: () {},
        onMoveRelative: (dx, dy) => moves.add((dx, dy)),
        requestLock: ({int? viewId, Rect? rect}) async => true,
        requestUnlock: ({int? viewId}) async {},
        events: events.stream,
        isSupported: () => true,
      );

      expect(await session.lock(viewId: 7, rect: const Rect.fromLTWH(0, 0, 800, 600)), isTrue);
      // Event for another view is ignored.
      events.add({'kind': 'delta', 'viewId': 8, 'dx': 50, 'dy': 50});
      // Fractional deltas accumulate cleanly.
      events.add({'kind': 'delta', 'viewId': 7, 'dx': 0.4, 'dy': -0.4});
      events.add({'kind': 'delta', 'viewId': 7, 'dx': 0.4, 'dy': -0.4});
      events.add({'kind': 'delta', 'viewId': 7, 'dx': 0.4, 'dy': -0.4});
      // Large flick splits into +-1200 chunks without dropping displacement.
      events.add({'kind': 'delta', 'viewId': 7, 'dx': 2500, 'dy': -1300});
      await Future<void>.delayed(Duration.zero);

      expect(moves, [
        (1, -1),
        (1200, -1200),
        (1200, -100),
        (100, 0),
      ]);

      session.dispose();
      await events.close();
    });
  });

  testWidgets('Mac pointer prompts keep the default keys on one line and custom key names intact', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 420);
    addTearDown(tester.view.reset);
    const card = ValueKey('lock-card');

    Future<void> show(PointerLockNotice notice, String shortcut, {double scale = 1}) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Stack(
              children: [PointerLockBanner(cardKey: card, notice: notice, shortcut: shortcut)],
            ),
          ),
        ),
      );
    }

    for (final notice in PointerLockNotice.values) {
      await show(notice, '⌃⌥↩');
      expect(tester.getSize(find.byKey(card)).height, lessThanOrEqualTo(36));
      expect(tester.getCenter(find.text('⌃')).dx, lessThan(tester.getCenter(find.text('⌥')).dx));
      expect(tester.getCenter(find.text('⌥')).dx, lessThan(tester.getCenter(find.text('↩')).dx));
    }
    await show(PointerLockNotice.locked, '⇧⌘F12', scale: 2);
    expect(find.text('⇧'), findsOneWidget);
    expect(find.text('⌘'), findsOneWidget);
    expect(find.text('F12'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('RemoteScreen PC host mouse', () {
    for (final (platform, expectedShortcut) in const [
      (TargetPlatform.macOS, '⌃⌥↩'),
      (TargetPlatform.windows, 'Ctrl+Alt+Enter'),
      (TargetPlatform.linux, 'Ctrl+Alt+Enter'),
    ]) {
      testWidgets('${platform.name}: captures on click, sends relative deltas & atPointer clicks, unlocks via shortcut without leaking Enter', (
        tester,
      ) async {
        final lock = _MockPointerLock(tester)..install();
        addTearDown(lock.dispose);

        final inputs = await _mountRemote(
          tester,
          RemoteScreen(
            target: _target,
            localCursor: false,
            onPhase: (_, _) {},
          ),
          platform: platform,
        );
        inputs.clear();

        // Hovering before capture does not lock or emit absolute moves.
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: const Offset(300, 300));
        await mouse.moveTo(const Offset(500, 300));
        await tester.pump();
        expect(lock.locked, isFalse);
        expect(inputs, isEmpty);

        // First click acquires pointer lock and is swallowed (no leaked remote click).
        await mouse.down(const Offset(500, 300));
        await tester.pump();
        await mouse.up();
        await tester.pump();
        expect(lock.locked, isTrue);
        expect(inputs, isEmpty);
        expect(find.byType(PointerLockBanner), findsOneWidget);
        if (platform == TargetPlatform.macOS) {
          expect(find.text(expectedShortcut), findsNothing);
          for (final cap in ['⌃', '⌥', '↩']) {
            expect(find.text(cap), findsOneWidget);
          }
        } else {
          expect(find.textContaining(expectedShortcut), findsOneWidget);
        }

        // Moving while locked does NOT emit absolute moves; native deltas emit move-relative.
        await mouse.moveTo(const Offset(999, 300));
        await tester.pump();
        await lock.emit({'kind': 'delta', 'dx': 240, 'dy': -15});
        await lock.emit({'kind': 'delta', 'dx': 240, 'dy': 0});
        expect(inputs.where((e) => e['kind'] == 'move'), isEmpty);
        expect(inputs.where((e) => e['kind'] == 'move-relative').toList(), [
          {'kind': 'move-relative', 'dx': 240, 'dy': -15},
          {'kind': 'move-relative', 'dx': 240, 'dy': 0},
        ]);

        // Clicking while locked emits click with atPointer: true (no warp to local coord).
        inputs.clear();
        await mouse.down(const Offset(500, 300));
        await tester.pump();
        await mouse.up();
        await tester.pump();
        expect(inputs, [
          {'kind': 'click', 'x': 0.0, 'y': 0.0, 'button': 0, 'down': true, 'atPointer': true},
          {'kind': 'click', 'x': 0.0, 'y': 0.0, 'button': 0, 'down': false, 'atPointer': true},
        ]);

        // Shortcut unlocks locally without forwarding Enter to remote.
        inputs.clear();
        await _pressLockShortcut(tester);
        expect(lock.locked, isFalse);
        expect(inputs.where((e) => e['key'] == 'Enter'), isEmpty);
        expect(find.textContaining('已解锁，点击画面或按'), findsOneWidget);

        // Subsequent hovers must NOT auto-recapture.
        await mouse.moveTo(const Offset(420, 310));
        await tester.pump();
        expect(lock.locked, isFalse);

        // Pressing shortcut again re-locks without leaking Enter.
        inputs.clear();
        await _pressLockShortcut(tester);
        expect(lock.locked, isTrue);
        expect(inputs.where((e) => e['key'] == 'Enter'), isEmpty);

        await _unmount(tester);
      });
    }

    testWidgets('localCursor=true keeps absolute coordinates and never locks pointer', (
      tester,
    ) async {
      final lock = _MockPointerLock(tester)..install();
      addTearDown(lock.dispose);

      final inputs = await _mountRemote(
        tester,
        RemoteScreen(target: _target, localCursor: true, onPhase: (_, _) {}),
        platform: TargetPlatform.macOS,
      );
      inputs.clear();

      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.calls, isEmpty);
      expect(inputs.where((e) => e['kind'] == 'move-relative'), isEmpty);
      expect(
        inputs.where((e) => e['kind'] == 'click' && e['atPointer'] != true),
        hasLength(2),
      );

      await _unmount(tester);
    });

    testWidgets('auto-releases on overlay block, modal dialog, lifecycle blur, mode switch, and disconnect', (
      tester,
    ) async {
      final lock = _MockPointerLock(tester)..install();
      addTearDown(lock.dispose);

      var localCursor = false;
      var blocked = false;
      late StateSetter rebuild;
      await _mountRemote(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return RemoteScreen(
              target: _target,
              localCursor: localCursor,
              pointerLockBlocked: blocked,
              onPhase: (_, _) {},
            );
          },
        ),
        platform: TargetPlatform.windows,
      );

      // Click to lock -> blocked by Control Center overlay releases lock.
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.locked, isTrue);

      rebuild(() => blocked = true);
      await tester.pump();
      expect(lock.locked, isFalse);

      // Re-open -> click to lock -> opening a modal dialog releases lock.
      rebuild(() => blocked = false);
      await tester.pump();
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.locked, isTrue);

      final ctx = tester.element(find.byType(RemoteScreen));
      unawaited(
        showDialog<void>(
          context: ctx,
          builder: (_) => const SizedBox(width: 100, height: 100),
        ),
      );
      await tester.pumpAndSettle();
      expect(lock.locked, isFalse);
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();

      // Re-lock -> app lifecycle inactive releases lock.
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(lock.locked, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // Re-lock -> switching to localCursor=true releases lock.
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      rebuild(() => localCursor = true);
      await tester.pump();
      expect(lock.locked, isFalse);

      // Switch back -> re-lock -> disconnect (`ended`) releases lock.
      rebuild(() => localCursor = false);
      await tester.pump();
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      await _sendViewerEvent(tester, {'kind': 'ended'});
      expect(lock.locked, isFalse);

      await _unmount(tester);
    });

    testWidgets('actual-size scrollbars never trigger pointer lock or leak remote input in remote-mouse mode', (
      tester,
    ) async {
      final lock = _MockPointerLock(tester)..install();
      addTearDown(lock.dispose);

      final inputs = await _mountRemote(
        tester,
        RemoteScreen(
          target: _target,
          localCursor: false,
          actualSize: true,
          onPhase: (_, _) {},
        ),
        platform: TargetPlatform.macOS,
        windowSize: const Size(1000, 600),
        video: const Size(1920, 1080),
      );
      inputs.clear();

      final hThumb = find.byKey(const ValueKey('actual-size-horizontal-thumb'));
      final vThumb = find.byKey(const ValueKey('actual-size-vertical-thumb'));
      expect(hThumb, findsOneWidget);
      expect(vThumb, findsOneWidget);

      // Dragging horizontal and vertical scrollbars never locks or sends input.
      await tester.drag(hThumb, const Offset(200, 0));
      await tester.pump();
      await tester.drag(vThumb, const Offset(0, 150));
      await tester.pump();
      expect(lock.locked, isFalse);
      expect(lock.calls, isEmpty);
      expect(inputs, isEmpty);

      // Clicking inside the picture area locks with a rect excluding the 12px scrollbar gutters.
      await tester.tapAt(const Offset(400, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      final lockArgs = lock.calls.last.$2!;
      expect((lockArgs['width'] as num).toDouble(), closeTo(988, 0.5));
      expect((lockArgs['height'] as num).toDouble(), closeTo(588, 0.5));

      await _unmount(tester);
    });

    testWidgets('SessionControl session.mouse inspects and toggles localCursor & pointerLocked', (
      tester,
    ) async {
      final lock = _MockPointerLock(tester)..install();
      addTearDown(lock.dispose);

      var localCursor = true;
      late StateSetter rebuild;
      await _mountRemote(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return RemoteScreen(
              target: _target,
              localCursor: localCursor,
              onLocalCursorChanged: (v) => rebuild(() => localCursor = v),
              onPhase: (_, _) {},
            );
          },
        ),
        platform: TargetPlatform.macOS,
      );

      final initial = await SessionControl.handle({
        'device': _target.target,
        'cmd': 'session.mouse',
        'args': <String, Object?>{},
      }) as Map;
      expect(initial, {'localCursor': true, 'pointerLocked': false});

      await SessionControl.handle({
        'device': _target.target,
        'cmd': 'session.mouse',
        'args': {'localCursor': false},
      });
      await tester.pump();
      expect(localCursor, isFalse);

      final lockedRes = await SessionControl.handle({
        'device': _target.target,
        'cmd': 'session.mouse',
        'args': {'locked': true},
      }) as Map;
      await tester.pump();
      expect(lockedRes, {'localCursor': false, 'pointerLocked': true});
      expect(lock.locked, isTrue);

      await _unmount(tester);
    });
  });

  group('SessionViewportCanvas detached windows', () {
    Future<void> checkDetached(WidgetTester tester, TargetPlatform platform) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final lock = _MockPointerLock(tester)..install();
      addTearDown(lock.dispose);

      final sent = <Map<String, Object?>>[];
      var blocked = false;
      late StateSetter rebuild;
      final mac = platform == TargetPlatform.macOS;
      var shared = SessionSharedState(
        isLive: true,
        canControl: true,
        viewOnly: false,
        localCursor: false,
        remotePlatform: 'windows',
        pointerLockShortcut: mac ? '⌃⌥↩' : 'Ctrl+Alt+Enter',
      );
      final viewport = const WindowViewportState(
        viewportId: 'display:1',
        kind: ViewportKind.display,
        slot: 1,
        epoch: 2,
        displayId: 'disp-2',
        streamToken: 'tok-1',
        remoteLogicalSize: Size(1920, 1080),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return SessionViewportCanvas(
                  shared: shared,
                  viewport: viewport,
                  pointerLockBlocked: blocked,
                  nativeViewOverride: const SizedBox.expand(),
                  inputSenderOverride: (_, payload) {
                    final wrapped = viewportInput(viewport, payload);
                    if (wrapped != null) sent.add(wrapped);
                  },
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // Click acquires lock without leaking click.
      await tester.tapAt(const Offset(450, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      expect(sent, isEmpty);

      if (mac) {
        expect(find.text('↩'), findsOneWidget);
        rebuild(() => shared = shared.copyWith(pointerLockShortcut: '⇧⌘F12'));
        await tester.pump();
        expect(find.text('F12'), findsOneWidget);
        expect(find.text('↩'), findsNothing);
        rebuild(() => shared = shared.copyWith(pointerLockShortcut: '⌃⌥↩'));
        await tester.pump();
      } else {
        expect(find.textContaining('Ctrl+Alt+Enter'), findsOneWidget);
      }

      // Relative deltas pass through viewportInput without targetDisplay/multiScreenEpoch.
      await lock.emit({'kind': 'delta', 'dx': 88, 'dy': -24});
      expect(sent, [
        {'kind': 'move-relative', 'dx': 88, 'dy': -24},
      ]);

      // Click while locked sends atPointer without targetDisplay.
      sent.clear();
      await tester.tapAt(const Offset(450, 300));
      await tester.pump();
      expect(sent, [
        {'kind': 'click', 'x': 0.0, 'y': 0.0, 'atPointer': true, 'button': 0, 'down': true},
        {'kind': 'click', 'x': 0.0, 'y': 0.0, 'atPointer': true, 'button': 0, 'down': false},
      ]);

      // Ctrl+Alt+Enter unlocks without sending Enter.
      sent.clear();
      await _pressLockShortcut(tester);
      expect(lock.locked, isFalse);
      expect(sent.where((e) => e['key'] == 'Enter'), isEmpty);

      // Re-lock and block with overlay -> unlocks.
      await tester.tapAt(const Offset(450, 300));
      await tester.pump();
      expect(lock.locked, isTrue);
      rebuild(() => blocked = true);
      await tester.pump();
      expect(lock.locked, isFalse);

      await _unmount(tester);
    }

    for (final platform in [TargetPlatform.windows, TargetPlatform.macOS]) {
      testWidgets(
        '${platform.name}: capture, shortcut display, relative input and release',
        (tester) => checkDetached(tester, platform),
      );
    }
  });
}
