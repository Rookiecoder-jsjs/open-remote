// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_native/openremote_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openremote_native');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('unsupported platforms report unknown / none without calling native', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await OpenRemoteNative.info(), same(ORNativeInfo.unknown));
    expect(await OpenRemoteNative.enableBackdrop(dark: false), ORNativeBackdrop.none);
  });

  test('missing plugin falls back instead of throwing', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(await OpenRemoteNative.info(), same(ORNativeInfo.unknown));
    expect(await OpenRemoteNative.enableBackdrop(dark: true), ORNativeBackdrop.none);
  });

  test('parses info and backdrop results', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'info' => {'os': 'windows', 'major': 11, 'minor': 0, 'build': 26100},
        'enableBackdrop' => 'mica',
        _ => null,
      };
    });
    final info = await OpenRemoteNative.info();
    expect(info.supportsMica, isTrue);
    expect(info.isMacOS26, isFalse);
    expect(await OpenRemoteNative.enableBackdrop(dark: true), ORNativeBackdrop.mica);
    expect(calls.last.arguments, {'dark': true});
  });

  test('glass requires iOS 26 and a registered button factory', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    for (final (os, major, registered, expected) in [
      ('ios', 15, false, false),
      ('ios', 25, true, false),
      ('ios', 26, false, false),
      ('ios', 26, true, true),
      ('ios', 27, true, true),
      ('macos', 26, true, false),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async => {
        'os': os, 'major': major, 'glassBarButtons': registered,
      });
      expect((await OpenRemoteNative.info()).supportsGlassBarButtons, expected);
    }
  });

  test('macOS 26 is detected from the version', () {
    const info = ORNativeInfo(os: 'macos', major: 26, minor: 1, build: 0);
    expect(info.isMacOS26, isTrue);
    expect(info.supportsMica, isFalse);
  });

  test('desktop platforms report microphoneSupported and parse input list', () async {
    const remoteChannel = MethodChannel('openremote_native/remote');
    addTearDown(() => messenger.setMockMethodCallHandler(remoteChannel, null));
    for (final (platform, expected) in [
      (TargetPlatform.macOS, true),
      (TargetPlatform.windows, true),
      (TargetPlatform.linux, true),
      (TargetPlatform.android, false),
      (TargetPlatform.iOS, false),
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(ORRemote.microphoneSupported, expected, reason: '$platform');
    }

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    messenger.setMockMethodCallHandler(remoteChannel, (call) async {
      if (call.method == 'microphoneInputs') {
        return [
          {'uid': 'mic-1', 'name': 'USB Mic'},
          {'uid': 'mic-2', 'name': 'Headset Mic'},
          {'bad': 'ignored'},
        ];
      }
      return null;
    });
    final inputs = await ORRemote.microphoneInputs();
    expect(inputs, [
      (uid: 'mic-1', name: 'USB Mic'),
      (uid: 'mic-2', name: 'Headset Mic'),
    ]);
  });

  testWidgets('ORNativeTabBar forwards dark mode on create and update', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    final created = <Map<Object?, Object?>>[];
    final ids = <int>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method == 'create') {
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        created.add(args);
        ids.add(args['id'] as int);
      }
      return null;
    });

    const items = [
      ORNativeTabItem(label: '设备', icon: IconData(0xF39B), selectedIcon: IconData(0xF39C)),
      ORNativeTabItem(label: '我的', icon: IconData(0xF419), selectedIcon: IconData(0xF41A)),
    ];

    Future<void> pump(bool dark) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ORNativeTabBar(
            items: items,
            index: 0,
            dark: dark,
            onChanged: (_) {},
            fallback: (_) => const SizedBox(),
          ),
        ),
      );
      await tester.pump();
    }

    await pump(false);
    final id = ids.single;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [390.0, 600.0, 1366.0]) {
      tester.view.physicalSize = Size(width, 820);
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.byType(UiKitView));
      expect(rect.width, width < 600 ? width : 440);
      expect(rect.center.dx, width / 2);
      expect(rect.height, 84);
    }
    final view = tester.widget<UiKitView>(find.byType(UiKitView));
    expect(view.creationParams, containsPair('dark', false));

    final updates = <MethodCall>[];
    final viewChannel = MethodChannel('openremote_native/tabbar_$id');
    messenger.setMockMethodCallHandler(viewChannel, (call) async {
      updates.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(viewChannel, null));

    await pump(true);
    expect(updates.map((c) => (c.method, c.arguments)), [('setDark', true)]);

    await pump(false);
    expect(updates.last.method, 'setDark');
    expect(updates.last.arguments, false);
  });

  testWidgets('ORNativeTabBar yields while covered by a modal route', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (_) async => null);

    const items = [
      ORNativeTabItem(label: '设备', icon: IconData(0xF39B), selectedIcon: IconData(0xF39C)),
      ORNativeTabItem(label: '我的', icon: IconData(0xF419), selectedIcon: IconData(0xF41A)),
    ];

    late BuildContext homeContext;
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xFF000000),
        pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
          settings: settings,
          pageBuilder: (context, _, _) => builder(context),
        ),
        home: Builder(
          builder: (context) {
            homeContext = context;
            return Align(
              alignment: Alignment.bottomCenter,
              child: ORNativeTabBar(
                items: items,
                index: 0,
                onChanged: (_) {},
                fallback: (_) => const SizedBox(),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsOneWidget);

    final routeFuture = showGeneralDialog<void>(
      context: homeContext,
      pageBuilder: (_, _, _) => const Center(child: Text('modal')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsNothing);

    Navigator.of(homeContext).pop();
    await routeFuture;
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsOneWidget);
  });

  test('iOS invokes maxRefreshRate and preferRefreshRate channel methods', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'maxRefreshRate') return 120.0;
      if (call.method == 'preferRefreshRate') return 120.0;
      return null;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });

    expect(await OpenRemoteNative.maxRefreshRate(), 120.0);
    expect(await OpenRemoteNative.preferRefreshRate(120), 120.0);
    expect(calls.length, 2);
    expect(calls[0].method, 'maxRefreshRate');
    expect(calls[0].arguments, isNull);
    expect(calls[1].method, 'preferRefreshRate');
    expect(calls[1].arguments, {'hz': 120});
  });

  test('iOS displayCutoutInsets parses single-side cutout and tracks orientation pushes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'displayCutoutInsets') {
        return {'left': 62.0, 'top': 0.0, 'right': 0.0, 'bottom': 0.0};
      }
      return null;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
      OpenRemoteNative.displayCutout.value = null;
    });

    final initial = await OpenRemoteNative.displayCutoutInsets();
    expect(initial, const EdgeInsets.fromLTRB(62, 0, 0, 0));
    expect(OpenRemoteNative.displayCutout.value, initial);

    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('displayCutoutInsetsChanged', {
          'left': 0.0,
          'top': 0.0,
          'right': 62.0,
          'bottom': 0.0,
        }),
      ),
      (_) {},
    );
    expect(
      OpenRemoteNative.displayCutout.value,
      const EdgeInsets.fromLTRB(0, 0, 62, 0),
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await OpenRemoteNative.displayCutoutInsets(), isNull);
  });
}
