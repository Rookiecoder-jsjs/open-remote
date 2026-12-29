// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

void main() {
  testWidgets('blur follows the painted capsule and subpixel motion', (
    tester,
  ) async {
    final history = <List<ORBlurPanel>>[];
    final blur = ORNativeBlurController(onPanels: history.add)..active = true;
    addTearDown(blur.dispose);
    final pill = RepaintBoundary(
      child: ORNativeBlurRegion(
        borderRadius: BorderRadius.circular(ORRadius.pill),
        inset: const EdgeInsets.only(top: 8),
        child: const SizedBox(width: 120, height: 40),
      ),
    );
    Future<void> draw(double dx) => tester.pumpWidget(
      ORNativeBlurScope(
        controller: blur,
        child: Align(
          alignment: Alignment.topLeft,
          child: Transform.translate(
            offset: Offset(dx, 10),
            child: Transform.scale(
              alignment: Alignment.topLeft,
              scale: 0.75,
              child: pill,
            ),
          ),
        ),
      ),
    );

    await draw(10);
    final panel = history.single.single;
    expect(panel.rect, const Rect.fromLTWH(10, 16, 90, 24));
    for (final key in [
      'radius',
      'radiusTL',
      'radiusTR',
      'radiusBR',
      'radiusBL',
    ]) {
      expect(panel.toMap()[key], closeTo(12, 0.001));
    }
    await draw(10.2);
    expect(history.last.single.rect.left, closeTo(10.2, 0.001));
    await draw(10.2);
    expect(history, hasLength(2));
  });

  testWidgets('a sliding panel stops at the dock and clears when clipped', (
    tester,
  ) async {
    final history = <List<ORBlurPanel>>[];
    final blur = ORNativeBlurController(onPanels: history.add)..active = true;
    addTearDown(blur.dispose);
    final panel = RepaintBoundary(
      child: ORNativeBlurRegion(
        borderRadius: BorderRadius.circular(28),
        child: const SizedBox(width: 300, height: 400),
      ),
    );
    Future<void> draw(Offset slide) => tester.pumpWidget(
      ORNativeBlurScope(
        controller: blur,
        child: Align(
          alignment: Alignment.topLeft,
          child: ClipRect(
            child: FractionalTranslation(translation: slide, child: panel),
          ),
        ),
      ),
    );

    await draw(Offset.zero);
    expect(history.single.single.topRight, 28);
    await draw(const Offset(.5, 0));
    final side = history.last.single;
    expect(side.rect, const Rect.fromLTWH(150, 0, 150, 400));
    expect(
      [side.topLeft, side.topRight, side.bottomRight, side.bottomLeft],
      [28, 0, 0, 28],
    );
    await draw(const Offset(0, .25));
    final sheet = history.last.single;
    expect(sheet.rect, const Rect.fromLTWH(0, 100, 300, 300));
    expect(
      [sheet.topLeft, sheet.topRight, sheet.bottomRight, sheet.bottomLeft],
      [28, 28, 0, 0],
    );
    await draw(const Offset(1.05, 0));
    expect(history.last, isEmpty);
  });

  testWidgets('ORNativeBlurScope tracks elevated menus and popovers and clears on close', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final history = <List<ORBlurPanel>>[];
    final blur = ORNativeBlurController(onPanels: history.add);
    addTearDown(blur.dispose);

    var menuVisible = false;
    late StateSetter setHostState;
    late BuildContext anchorContext;

    await tester.pumpWidget(
      ORPlatformScope(
        profile: ORPlatformProfile.forHost(ORHost.macos26).withNativeBackdrop(true),
        child: MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          builder: (context, child) =>
              ORNativeBlurScope(controller: blur, child: child!),
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return Scaffold(
                body: Stack(
                  children: [
                    Positioned(
                      top: 12,
                      left: 200,
                      child: Builder(
                        builder: (ctx) {
                          anchorContext = ctx;
                          return const SizedBox(width: 40, height: 30);
                        },
                      ),
                    ),
                    Positioned(
                      top: 50,
                      right: 12,
                      child: OROpticalReveal(
                        visible: menuVisible,
                        child: const ORMenuPanel(
                          width: 240,
                          entries: [
                            ORMenuItem(label: 'Quality'),
                            ORMenuItem(label: 'Display'),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Activate native blur (simulating macOS AppKitView mounted).
    blur.active = true;
    await tester.pumpAndSettle();
    expect(history, isEmpty);

    // Opening the menu reveals native blur panels and skips Flutter BackdropFilter.
    setHostState(() => menuVisible = true);
    await tester.pumpAndSettle();
    expect(history, isNotEmpty);
    expect(history.last, hasLength(1));
    expect(history.last.single.rect.width, closeTo(240, 2));
    expect(history.last.single.opacity, closeTo(1.0, 0.01));
    expect(find.byType(BackdropFilter), findsNothing);

    // Closing the menu clears all native blur panels once the optical fade ends.
    setHostState(() => menuVisible = false);
    await tester.pumpAndSettle();
    expect(history.last, isEmpty);

    // Opening a popover card with arrow registers its body rect (inset by arrow height).
    showOUPopover<void>(
      anchorContext,
      alignRight: false,
      builder: (_) => const ORPopoverCard(
        width: 300,
        child: SizedBox(height: 120, child: Text('Network')),
      ),
    );
    await tester.pumpAndSettle();
    expect(history.last, hasLength(1));
    expect(history.last.single.rect.width, closeTo(300, 2));
    expect(history.last.single.radius, closeTo(ORRadius.lg, 0.5));
    expect(find.byType(BackdropFilter), findsNothing);

    // Deactivating native blur immediately clears panels and restores Flutter BackdropFilter.
    blur.active = false;
    await tester.pumpAndSettle();
    expect(history.last, isEmpty);
    expect(find.byType(BackdropFilter), findsOneWidget);

    Navigator.of(anchorContext).pop();
    await tester.pumpAndSettle();
  });
}
