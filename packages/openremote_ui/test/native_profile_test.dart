// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

void main() {
  test('forOS maps versions to hosts', () {
    expect(ORPlatformProfile.forOS('macos', 26).host, ORHost.macos26);
    expect(ORPlatformProfile.forOS('macos', 15).host, ORHost.macos15);
    expect(ORPlatformProfile.forOS('ios', 26).host, ORHost.ios26);
    expect(ORPlatformProfile.forOS('windows', 11).sidebar, ORMaterialEffect.mica);
  });

  test('native backdrop reserves the macOS title bar only', () {
    expect(ORPlatformProfile.forHost(ORHost.macos26).withNativeBackdrop(true).titleBarInset, 28);
    expect(ORPlatformProfile.forHost(ORHost.windows11).withNativeBackdrop(true).titleBarInset, 0);
    expect(ORPlatformProfile.forHost(ORHost.macos26).withNativeBackdrop(false).titleBarInset, 0);
  });

  test('Mica content layer is limited to Windows 11 with a native backdrop', () {
    expect(ORPlatformProfile.forHost(ORHost.windows11).micaBackdrop, isFalse);
    expect(
      ORPlatformProfile.forHost(ORHost.windows11).withNativeBackdrop(true).micaBackdrop,
      isTrue,
    );
    for (final host in [
      ORHost.macos26,
      ORHost.macos15,
      ORHost.ios26,
      ORHost.ios,
      ORHost.android,
      ORHost.web,
      ORHost.other,
    ]) {
      expect(
        ORPlatformProfile.forHost(host).withNativeBackdrop(true).micaBackdrop,
        isFalse,
        reason: '$host',
      );
    }
  });

  testWidgets('content surface is translucent only over Windows Mica', (tester) async {
    Future<(Color, Color)> read(ORPlatformProfile profile, Brightness brightness) async {
      late Color content, page;
      await tester.pumpWidget(
        Theme(
          data: ORTheme.build(brightness: brightness),
          child: ORPlatformScope(
            profile: profile,
            child: Builder(
              builder: (context) {
                content = context.or.contentSurface;
                page = context.or.pageBackground;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      return (content, page);
    }

    final mica = ORPlatformProfile.forHost(ORHost.windows11).withNativeBackdrop(true);
    for (final brightness in Brightness.values) {
      final colors = brightness == Brightness.dark
          ? ORColors.dark(ORAccent.blue)
          : ORColors.light(ORAccent.blue);
      final (content, page) = await read(mica, brightness);
      final expected = brightness == Brightness.dark
          ? colors.background.withValues(alpha: 0.25)
          : colors.surface.withValues(alpha: 0.50);
      expect(content, expected, reason: '$brightness');
      expect(content.a, greaterThan(0), reason: '$brightness');
      expect(content.a, lessThan(1), reason: '$brightness');
      expect(page, Colors.transparent, reason: '$brightness');
    }

    final darkSurface = ORColors.dark(ORAccent.blue).surface;
    for (final profile in [
      ORPlatformProfile.forHost(ORHost.windows11),
      ORPlatformProfile.forHost(ORHost.macos26).withNativeBackdrop(true),
      ORPlatformProfile.forHost(ORHost.macos15).withNativeBackdrop(true),
      ORPlatformProfile.forHost(ORHost.android),
      ORPlatformProfile.forHost(ORHost.other).withNativeBackdrop(true),
    ]) {
      final (content, page) = await read(profile, Brightness.dark);
      expect(content, darkSurface, reason: '${profile.host}');
      expect(page, darkSurface, reason: '${profile.host}');
    }
  });

  testWidgets('glass skips the Flutter blur when the host draws the material', (tester) async {
    Future<void> pump(ORPlatformProfile p) => tester.pumpWidget(MaterialApp(
          theme: ORTheme.build(brightness: Brightness.light),
          home: ORPlatformScope(profile: p, child: const ORGlass(child: SizedBox(width: 100, height: 40))),
        ));
    final mica = ORPlatformProfile.forHost(ORHost.windows11);
    await pump(mica);
    expect(find.byType(BackdropFilter), findsOneWidget);
    await pump(mica.withNativeBackdrop(true));
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('on-accent button keeps dark text in dark mode', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: ORTheme.build(brightness: Brightness.dark),
      home: const Center(child: OROnAccentButton(label: '断开所有远控')),
    ));
    final text = tester.widget<Text>(find.text('断开所有远控'));
    expect(text.style?.color, OROnAccentButton.foreground);
  });

  testWidgets('caption buttons call the window hooks', (tester) async {
    final calls = <String>[];
    ORWindowChrome.minimize = () => calls.add('min');
    ORWindowChrome.close = () => calls.add('close');
    addTearDown(() => ORWindowChrome.minimize = ORWindowChrome.close = null);
    await tester.pumpWidget(MaterialApp(
      theme: ORTheme.build(brightness: Brightness.light),
      home: const Scaffold(body: ORWindowTitleBar(title: Text('OpenRemote'))),
    ));
    await tester.tap(find.byIcon(AppIcons.windowMinimize));
    await tester.tap(find.byIcon(AppIcons.close));
    expect(calls, ['min', 'close']);
    expect(find.text('OpenRemote'), findsOneWidget);
  });
}
