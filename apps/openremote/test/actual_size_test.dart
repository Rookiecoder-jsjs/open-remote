// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/remote_screen.dart';
import 'package:openremote_app/pages/session.dart';
import 'package:openremote_app/pages/session/actual_size_scrollbars.dart';
import 'package:openremote_app/pages/session/session_displays.dart';
import 'package:openremote_app/pages/session/session_multiscreen.dart';
import 'package:openremote_app/pages/session/session_toolbar.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('openremote_native/remote');
const _target = RemoteTarget(
  server: 'https://relay.example.com',
  token: 'test',
  source: 'source',
  target: 'actual',
);

final _hThumb = find.byKey(const ValueKey('actual-size-horizontal-thumb'));
final _vThumb = find.byKey(const ValueKey('actual-size-vertical-thumb'));
final _hTrack = find.byKey(const ValueKey('actual-size-horizontal-track'));
final _vTrack = find.byKey(const ValueKey('actual-size-vertical-track'));

Future<List<Map<Object?, Object?>>> _open(
  WidgetTester tester,
  Widget child, {
  double density = 1,
  Brightness brightness = Brightness.light,
  Size windowSize = const Size(1000, 600),
  Size video = const Size(1920, 1080),
  bool nativeVideo = false,
  List<Map<Object?, Object?>>? hdrViewports,
}) async {
  tester.view.physicalSize = windowSize * density;
  tester.view.devicePixelRatio = density;
  addTearDown(tester.view.reset);
  final inputs = <Map<Object?, Object?>>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    if (call.method == 'viewerStart') {
      return {'id': 'actual', 'textureId': 1, if (nativeVideo) 'nativeVideo': true};
    }
    if (call.method == 'viewerInput') {
      inputs.add(call.arguments as Map<Object?, Object?>);
    }
    if (call.method == 'viewerHdrViewport') {
      hdrViewports?.add((call.arguments as Map).cast<Object?, Object?>());
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  await tester.pumpWidget(
    MaterialApp(
      theme: ORTheme.build(brightness: brightness),
      locale: const Locale('zh'),
      supportedLocales: const [Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(body: child),
    ),
  );
  await tester.pump();
  for (final event in [
    {'kind': 'accepted', 'mode': 'control'},
    {'kind': 'video-size', 'width': video.width.toInt(), 'height': video.height.toInt()},
  ]) {
    await _sendViewerEvent(tester, event);
  }
  await tester.pump(const Duration(seconds: 1));
  return inputs;
}

Future<void> _sendViewerEvent(WidgetTester tester, Map<String, Object?> event) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    _channel.codec.encodeMethodCall(MethodCall('viewerEvent', {'id': 'actual', 'event': event})),
    (_) {},
  );
  await tester.pump();
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 20));
}

Rect _picture(WidgetTester tester) => tester.getRect(find.byType(Texture));

RemoteScreen _screen({bool actual = true, SessionMultiScreen? multiScreen}) =>
    RemoteScreen(target: _target, actualSize: actual, multiScreen: multiScreen, onPhase: (_, _) {});

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('shows one remote pixel per screen pixel', (tester) async {
    await _open(tester, _screen(), density: 2);
    expect(_picture(tester), const Rect.fromLTWH(20, 30, 960, 540));
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsNothing);
    expect(_hTrack, findsNothing);
    expect(_vTrack, findsNothing);
    await _close(tester);
  });

  testWidgets('actual size follows decoded pixels when an 8K desktop changes stream size', (
    tester,
  ) async {
    final displays = SessionDisplays();
    final stats = ValueNotifier(const RemoteStats());
    addTearDown(displays.dispose);
    addTearDown(stats.dispose);
    final inputs = await _open(
      tester,
      RemoteScreen(
        target: _target,
        actualSize: true,
        displays: displays,
        stats: stats,
        onPhase: (_, _) {},
      ),
      density: 2,
      windowSize: const Size(1280, 754),
      video: const Size(2848, 1440),
    );
    await _sendViewerEvent(tester, {
      'kind': 'display-list',
      'current': 'second',
      'displays': [
        {'id': 'first', 'name': '1', 'width': 2848, 'height': 1440, 'virtual': true},
        {'id': 'second', 'name': '2', 'width': 7680, 'height': 4320, 'virtual': true},
      ],
    });
    expect(displays.desktopSize(stats.value), const Size(7680, 4320));
    Future<void> stream(int width, int height) =>
        _sendViewerEvent(tester, {'kind': 'video-size', 'width': width, 'height': height});
    await stream(4096, 2304);
    expect(_picture(tester).size * 2, const Size(4096, 2304));
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);
    await tester.drag(_hThumb, const Offset(1000, 0));
    await tester.pump();
    await tester.drag(_vThumb, const Offset(0, 600));
    await tester.pump();
    expect(_picture(tester), const Rect.fromLTWH(-780, -410, 2048, 1152));
    inputs.clear();
    await tester.tapAt(const Offset(244, 166));
    await tester.pump();
    final click = inputs.last['input'] as Map<Object?, Object?>;
    expect(click['kind'], 'click');
    expect(click['x'], .5);
    expect(click['y'], .5);

    // The host display is unchanged, the automatic stream just got smaller.
    await stream(1920, 1080);
    expect(_picture(tester), const Rect.fromLTWH(160, 107, 960, 540));
    expect(find.byType(ActualSizeScrollbar), findsNothing);
    await stream(4096, 2304);
    expect(_picture(tester), const Rect.fromLTWH(0, 0, 2048, 1152));
    await _close(tester);
  });

  testWidgets('fractional DPI keeps the last physical pixel accessible', (tester) async {
    final inputs = await _open(tester, _screen(), density: 1.25, video: const Size(1250, 800));
    // The vertical gutter leaves 15 physical pixels to pan horizontally.
    await tester.drag(_hThumb, const Offset(60, 0));
    await tester.pump();
    await tester.drag(_vThumb, const Offset(0, 100));
    await tester.pump();
    expect(_picture(tester), const Rect.fromLTWH(-12, -52, 1000, 640));
    await tester.tapAt(const Offset(987.2, 587.2));
    await tester.pump();
    final click = inputs.last['input'] as Map<Object?, Object?>;
    expect(click['kind'], 'click');
    expect(click['x'], closeTo(1249 / 1250, 1e-9));
    expect(click['y'], closeTo(799 / 800, 1e-9));
    await _close(tester);
  });

  testWidgets('shrinking the stream during a thumb drag restores local input', (tester) async {
    final inputs = await _open(tester, _screen());
    inputs.clear(); // Ignore the initial cursor preference sent on connect.
    final drag = await tester.startGesture(tester.getCenter(_hThumb));
    await drag.moveBy(const Offset(150, 0));
    await tester.pump();
    await _sendViewerEvent(tester, {'kind': 'video-size', 'width': 800, 'height': 450});
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(inputs, isEmpty);
    expect(find.byType(ActualSizeScrollbar), findsNothing);
    await tester.tapAt(const Offset(500, 300));
    expect((inputs.last['input'] as Map)['kind'], 'click');
    await _close(tester);
  });

  testWidgets('fits the window otherwise', (tester) async {
    await _open(tester, _screen(actual: false));
    expect(_picture(tester).width, 1000);
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsNothing);
    await _close(tester);
  });

  testWidgets('shows scrollbars only on overflowing axes', (tester) async {
    await _open(tester, _screen(), video: const Size(1920, 500));
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsNothing);
    expect(_picture(tester), const Rect.fromLTWH(0, 44, 1920, 500));
    expect(tester.getRect(_hTrack).right, 998);
    await _close(tester);

    await _open(tester, _screen(), video: const Size(800, 1080));
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsOneWidget);
    expect(_picture(tester), const Rect.fromLTWH(94, 0, 800, 1080));
    expect(tester.getRect(_vTrack).bottom, 598);
    await _close(tester);
  });

  testWidgets('dragging scrollbar thumbs scrolls to each edge and maps coordinates accurately', (
    tester,
  ) async {
    final inputs = await _open(tester, _screen());
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);
    expect(tester.getRect(_hTrack).right, 986);
    expect(tester.getRect(_vTrack).bottom, 586);

    await tester.drag(_hThumb, const Offset(500, 0));
    await tester.pump();
    expect(_picture(tester).right, 988);
    expect(_picture(tester).top, 0);
    expect(tester.getRect(_hThumb).right, tester.getRect(_hTrack).right);

    await tester.drag(_vThumb, const Offset(0, 400));
    await tester.pump();
    expect(_picture(tester).bottom, 588);
    expect(_picture(tester).right, 988);
    expect(tester.getRect(_vThumb).bottom, tester.getRect(_vTrack).bottom);

    inputs.clear();
    await tester.tapAt(const Offset(500, 300));
    await tester.pump();
    final clickInput = inputs.last['input'] as Map<Object?, Object?>;
    expect(clickInput['kind'], 'click');
    expect(clickInput['x'], closeTo((500 + 932) / 1920, 1e-9));
    expect(clickInput['y'], closeTo((300 + 492) / 1080, 1e-9));

    await tester.drag(_hThumb, const Offset(-500, 0));
    await tester.pump();
    expect(_picture(tester).left, 0);
    expect(_picture(tester).bottom, 588);
    expect(tester.getRect(_hThumb).left, tester.getRect(_hTrack).left);

    await tester.drag(_vThumb, const Offset(0, -400));
    await tester.pump();
    expect(_picture(tester).top, 0);
    expect(_picture(tester).left, 0);
    expect(tester.getRect(_vThumb).top, tester.getRect(_vTrack).top);

    await tester.tapAt(const Offset(950, 594));
    await tester.pump();
    expect(_picture(tester).right, 988);

    await tester.tapAt(const Offset(994, 550));
    await tester.pump();
    expect(_picture(tester).bottom, 588);

    await _close(tester);
  });

  testWidgets(
    'scrollbar drags and track clicks stay local while wheel events over the picture reach the remote',
    (tester) async {
      final inputs = await _open(tester, _screen());
      inputs.clear();

      // Focus remote picture first, then ensure interacting with scrollbar keeps focus.
      await tester.tapAt(const Offset(500, 300));
      await tester.pump();
      final focusedNode = FocusManager.instance.primaryFocus;
      expect(focusedNode, isNotNull);
      inputs.clear();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(500, 300));
      inputs.clear();
      await mouse.moveTo(const Offset(994, 300));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));
      expect(_picture(tester), const Rect.fromLTWH(0, 0, 1920, 1080));
      expect(inputs, isEmpty);

      // Drag vertical thumb diagonally out into the picture area.
      final vStart = tester.getCenter(_vThumb);
      await mouse.moveTo(vStart);
      await mouse.down(vStart);
      await tester.pump();
      await mouse.moveTo(vStart + const Offset(-200, 150));
      await tester.pump();
      await mouse.up();
      await tester.pump();
      expect(_picture(tester).top, lessThan(0));
      expect(inputs, isEmpty);
      expect(FocusManager.instance.primaryFocus, same(focusedNode));

      // Tap horizontal track near the end.
      await tester.tapAt(const Offset(950, 594));
      await tester.pump();
      expect(_picture(tester).right, 988);
      expect(inputs, isEmpty);
      expect(FocusManager.instance.primaryFocus, same(focusedNode));

      // Scroll wheel over scrollbar sends nothing to remote.
      await mouse.removePointer();
      final wheel = TestPointer(2, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(wheel.addPointer(location: const Offset(994, 300)));
      await tester.sendEventToBinding(wheel.scroll(const Offset(0, 40)));
      await tester.pump();
      expect(inputs, isEmpty);

      // Scroll wheel over picture sends normal remote wheel event with scrolled coordinates.
      await tester.sendEventToBinding(wheel.hover(const Offset(500, 300)));
      await tester.sendEventToBinding(wheel.scroll(const Offset(0, 60)));
      await tester.pump();
      final wheelEvents = inputs
          .map((e) => e['input'])
          .whereType<Map<Object?, Object?>>()
          .where((m) => m['kind'] == 'wheel')
          .toList();
      expect(wheelEvents, hasLength(1));
      final pic = _picture(tester);
      expect(wheelEvents.single['x'], closeTo((500 - pic.left) / 1920, 1e-9));
      expect(wheelEvents.single['y'], closeTo((300 - pic.top) / 1080, 1e-9));
      expect(wheelEvents.single['dy'], 60);

      await tester.sendEventToBinding(wheel.removePointer());
      await _close(tester);
    },
  );

  testWidgets('hovering or dragging along the edges never pans or generates extra moves', (
    tester,
  ) async {
    final inputs = await _open(tester, _screen());
    await tester.drag(_hThumb, const Offset(160, 0));
    await tester.drag(_vThumb, const Offset(0, 130));
    await tester.pump();
    final before = _picture(tester);
    expect(before.left, lessThan(0));
    expect(before.top, lessThan(0));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    const center = Offset(500, 300);
    await mouse.addPointer(location: center);
    for (final (edge, dragging) in const [(Offset(987, 587), false), (Offset(1, 1), true)]) {
      await mouse.moveTo(center);
      if (dragging) await mouse.down(center);
      await mouse.moveTo(edge);
      await tester.pump();
      final move = inputs.last['input'] as Map;
      expect(move['kind'], 'move');
      expect(move['x'], closeTo((edge.dx - before.left) / before.width, 1e-9));
      expect(move['y'], closeTo((edge.dy - before.top) / before.height, 1e-9));
      inputs.clear();
      await tester.pump(const Duration(milliseconds: 500));
      expect(_picture(tester), before);
      expect(inputs, isEmpty);
    }
    await mouse.up();
    await mouse.removePointer();
    await _close(tester);
  });

  for (final brightness in Brightness.values) {
    testWidgets('scrollbar gutters, corner and thumbs use the $brightness palette', (tester) async {
      await _open(tester, _screen(), brightness: brightness);
      final colors = tester.element(_hThumb).or.colors;
      expect(colors.brightness, brightness);
      for (final axis in Axis.values) {
        final gutter = find.byKey(ValueKey('actual-size-${axis.name}-gutter'));
        expect(tester.widget<ColoredBox>(gutter).color, colors.surfaceMuted);
      }
      final corner = find.byKey(const ValueKey('actual-size-corner'));
      expect(tester.widget<ColoredBox>(corner).color, colors.surfaceMuted);
      expect(tester.getRect(corner), const Rect.fromLTWH(988, 588, 12, 12));
      Color? fill(Finder f) =>
          (tester.widget<AnimatedContainer>(f).decoration as BoxDecoration).color;
      expect(fill(_hTrack), colors.divider);
      expect(fill(_vTrack), colors.divider);
      expect(fill(_hThumb), colors.textTertiary);
      expect(fill(_vThumb), colors.textTertiary);
      await _close(tester);
    });
  }

  testWidgets('respects DPR and window resizing without enlarging the window', (tester) async {
    await _open(tester, _screen(), density: 2, video: const Size(3840, 2160));
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);

    await tester.drag(_hThumb, const Offset(600, 0));
    await tester.pump();
    await tester.drag(_vThumb, const Offset(0, 400));
    await tester.pump();
    expect(_picture(tester), const Rect.fromLTWH(-932, -492, 1920, 1080));

    // Widen so horizontal fits while vertical still overflows.
    tester.view.physicalSize = const Size(2000, 500) * 2;
    await tester.pump();
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsOneWidget);
    expect(_picture(tester).left, 34);
    expect(_picture(tester).bottom, 588, reason: 'retain the current offset while it still fits');

    // Dragging vertical thumb back up works immediately without clamped lag.
    await tester.drag(_vThumb, const Offset(0, -400));
    await tester.pump();
    expect(_picture(tester).top, 0);

    // Shrink back so horizontal overflows again; horizontal starts cleanly at 0.
    tester.view.physicalSize = const Size(1200, 600) * 2;
    await tester.pump();
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);
    expect(_picture(tester).left, 0);

    // Enlarge so both axes fit; both scrollbars disappear and picture centers.
    tester.view.physicalSize = const Size(2000, 1200) * 2;
    await tester.pump();
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsNothing);
    expect(_picture(tester), const Rect.fromLTWH(40, 60, 1920, 1080));
    await _close(tester);
  });

  testWidgets('does not show scrollbars in multiscreen merged or split modes', (tester) async {
    final multiScreen = SessionMultiScreen(desktop: true);
    await _open(tester, _screen(multiScreen: multiScreen));

    final multiscreenEvent = <String, Object?>{
      'kind': 'multiscreen-state',
      'multiscreen': {
        'available': true,
        'epoch': 1,
        'tiles': [
          {'id': 'd1', 'slot': 0, 'x': 0, 'y': 0, 'width': 1920, 'height': 1080},
          {'id': 'd2', 'slot': 1, 'x': 1920, 'y': 0, 'width': 1920, 'height': 1080},
        ],
      },
      'textures': {'1': 2},
    };
    await _sendViewerEvent(tester, multiscreenEvent);
    multiScreen.choose(MultiScreenMode.merged);
    await _sendViewerEvent(tester, multiscreenEvent);
    expect(find.byType(MultiScreenPicture), findsOneWidget);
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsNothing);

    multiScreen.choose(MultiScreenMode.split);
    await _sendViewerEvent(tester, multiscreenEvent);
    expect(_hThumb, findsNothing);
    expect(_vThumb, findsNothing);

    await _close(tester);
    multiScreen.dispose();
  });

  testWidgets('the menu switches it and the device remembers without covering toolbar', (
    tester,
  ) async {
    await _open(tester, const SessionPreviewPage(remote: _target));
    expect(_picture(tester).width, lessThan(1000));
    await tester.tap(find.text('窗口'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('原始大小'));
    await tester.pump(const Duration(seconds: 1));
    expect(_picture(tester).width, 1920);
    expect(tester.getSize(find.byType(SessionPreviewPage)), const Size(1000, 600));
    final toolbar = tester.getRect(find.byType(SessionToolbar));
    final vBar = tester.getRect(
      find.byWidgetPredicate((w) => w is ActualSizeScrollbar && w.axis == Axis.vertical),
    );
    expect(vBar.top, tester.getTopLeft(find.byType(RemoteScreen)).dy);
    // The toolbar's hairline extends 0.6 points beyond the 46pt controls.
    expect(tester.getRect(_vTrack).top, greaterThanOrEqualTo(toolbar.bottom));
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);

    final store = await SharedPreferences.getInstance();
    expect(store.getKeys().where((k) => k.endsWith('.actualSize')).map(store.get), [true]);
    await _close(tester);

    await _open(tester, const SessionPreviewPage(remote: _target, menuOpen: false));
    expect(_picture(tester).width, 1920);
    expect(_hThumb, findsOneWidget);
    expect(_vThumb, findsOneWidget);
    await _close(tester);
  });

  testWidgets('Windows native viewport clips the picture before both scrollbars', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final hdrViewports = <Map<Object?, Object?>>[];
    await _open(tester, _screen(), nativeVideo: true, hdrViewports: hdrViewports);
    expect(hdrViewports, isNotEmpty);
    final excludes = hdrViewports.last['exclude'] as List<Object?>?;
    expect(excludes, [
      {'left': 0, 'top': 588, 'right': 1920, 'bottom': 1080},
      {'left': 988, 'top': 0, 'right': 1920, 'bottom': 1080},
    ]);
    await tester.drag(_hThumb, const Offset(600, 0));
    await tester.pump();
    expect(hdrViewports.last['right'], 988);

    tester.view.physicalSize = const Size(2000, 1200);
    await tester.pump();
    await tester.pump();
    expect(hdrViewports.last['exclude'], isNull);
    await _close(tester);
  });
}
