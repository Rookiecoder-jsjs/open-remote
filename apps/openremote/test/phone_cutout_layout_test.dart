// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const landscapePhone = Size(852, 393);
  const portraitPhone = Size(393, 852);
  const landscapeIPad = Size(1194, 834);

  Future<void> pumpSession(
    WidgetTester tester, {
    required Size size,
    required FakeViewPadding viewPadding,
    FakeViewPadding? padding,
    bool landscape = false,
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = viewPadding;
    tester.view.padding = padding ?? viewPadding;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: PhoneSessionPage(deviceName: 'Cutout Test', landscape: landscape),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> toggleAvoidObstructionsViaUi(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: find.byType(ORSessionDock),
        matching: find.byIcon(AppIcons.tune),
      ),
    );
    await tester.pumpAndSettle();

    final controls = find.byKey(const ValueKey('session-panel-controls'));
    final more = find.descendant(of: controls, matching: find.text('More'));
    if (more.hitTestable().evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        more.hitTestable(),
        140,
        scrollable: find
            .descendant(of: controls, matching: find.byType(Scrollable))
            .first,
      );
      await tester.pumpAndSettle();
    }
    await tester.tap(more);
    await tester.pumpAndSettle();

    final morePanel = find.byKey(const ValueKey('session-panel-more'));
    final advanced = find.descendant(
      of: morePanel,
      matching: find.text('Advanced options'),
    );
    if (advanced.hitTestable().evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        advanced.hitTestable(),
        140,
        scrollable: find
            .descendant(of: morePanel, matching: find.byType(Scrollable))
            .first,
      );
      await tester.pumpAndSettle();
    }
    await tester.tap(advanced);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Avoid screen cutouts'));
    await tester.pumpAndSettle();
  }

  test('sessionObstructionInsets respects both sides, top, iPad and off switch', () {
    expect(
      sessionObstructionInsets(
        padding: EdgeInsets.zero,
        viewPadding: const EdgeInsets.only(left: 44),
        landscape: true,
        avoidObstructions: true,
      ),
      const EdgeInsets.fromLTRB(44, 0, 0, 0),
    );
    expect(
      sessionObstructionInsets(
        padding: EdgeInsets.zero,
        viewPadding: const EdgeInsets.only(right: 44),
        landscape: true,
        avoidObstructions: true,
      ),
      const EdgeInsets.fromLTRB(0, 0, 44, 0),
    );
    expect(
      sessionObstructionInsets(
        padding: const EdgeInsets.fromLTRB(59, 0, 59, 21),
        viewPadding: const EdgeInsets.fromLTRB(59, 0, 59, 21),
        landscape: true,
        avoidObstructions: true,
      ),
      const EdgeInsets.fromLTRB(59, 0, 59, 0),
    );
    // iPad landscape: no cutout, only bottom home indicator -> zero wasted space.
    expect(
      sessionObstructionInsets(
        padding: const EdgeInsets.only(bottom: 20),
        viewPadding: const EdgeInsets.only(bottom: 20),
        landscape: true,
        avoidObstructions: true,
      ),
      EdgeInsets.zero,
    );
    // Portrait top cutout is avoided; bottom is cleared by the bottom dock SafeArea.
    expect(
      sessionObstructionInsets(
        padding: const EdgeInsets.only(top: 59, bottom: 34),
        viewPadding: const EdgeInsets.only(top: 59, bottom: 34),
        landscape: false,
        avoidObstructions: true,
      ),
      const EdgeInsets.fromLTRB(0, 59, 0, 0),
    );
    // Switch OFF: neither left, right, nor top is avoided.
    expect(
      sessionObstructionInsets(
        padding: const EdgeInsets.fromLTRB(59, 59, 59, 34),
        viewPadding: const EdgeInsets.fromLTRB(59, 59, 59, 34),
        landscape: true,
        avoidObstructions: false,
      ),
      EdgeInsets.zero,
    );
    // iOS single-side physicalCutout avoids ONLY the Dynamic Island side even
    // when viewPadding reports symmetric left/right safe areas.
    expect(
      sessionObstructionInsets(
        padding: const EdgeInsets.fromLTRB(62, 0, 62, 21),
        viewPadding: const EdgeInsets.fromLTRB(62, 0, 62, 21),
        landscape: true,
        avoidObstructions: true,
        physicalCutout: const EdgeInsets.only(left: 62),
      ),
      const EdgeInsets.fromLTRB(62, 0, 0, 0),
    );
  });

  testWidgets('landscape left cutout avoids left side and keeps dock at right edge', (
    tester,
  ) async {
    await pumpSession(
      tester,
      size: landscapePhone,
      viewPadding: const FakeViewPadding(left: 44),
      landscape: true,
    );

    final viewport = tester.getRect(
      find.byKey(const ValueKey('phone-session-viewport')),
    );
    final dock = tester.getRect(find.byType(ORSessionDock));
    final picture = tester.getRect(
      find.descendant(
        of: find.byKey(const ValueKey('phone-session-viewport')),
        matching: find.byType(ORWallpaper),
      ),
    );

    expect(viewport.left, 44);
    expect(viewport.right, landscapePhone.width);
    expect(viewport.top, 0);
    expect(viewport.bottom, landscapePhone.height);
    expect(dock.right, landscapePhone.width);
    expect(picture.center.dx, closeTo(viewport.center.dx, 0.5));
    expect(picture.center.dy, closeTo(viewport.center.dy, 0.5));
  });

  testWidgets(
    'landscape right cutout avoids right side and keeps dock & side panel inside right safe area',
    (tester) async {
      await pumpSession(
        tester,
        size: landscapePhone,
        viewPadding: const FakeViewPadding(right: 48),
        landscape: true,
      );

      final viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      final dock = tester.getRect(find.byType(ORSessionDock));
      final picture = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('phone-session-viewport')),
          matching: find.byType(ORWallpaper),
        ),
      );

      expect(viewport.left, 0);
      expect(viewport.right, landscapePhone.width - 48);
      expect(dock.right, landscapePhone.width - 48);
      expect(picture.right, lessThanOrEqualTo(landscapePhone.width - 48));
      expect(picture.center.dx, closeTo(viewport.center.dx, 0.5));
      expect(picture.center.dy, closeTo(viewport.center.dy, 0.5));

      // Open side operations panel and confirm it stays left of the dock (inside safe area).
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.byIcon(AppIcons.tune),
        ),
      );
      await tester.pumpAndSettle();
      final panelList = tester.getRect(
        find.byKey(const ValueKey('session-panel-controls')),
      );
      expect(panelList.right, lessThanOrEqualTo(dock.left + 0.5));
    },
  );

  testWidgets(
    'landscape updates immediately on 180° flip and iPhone Dynamic Island',
    (tester) async {
      await pumpSession(
        tester,
        size: landscapePhone,
        viewPadding: const FakeViewPadding(left: 52),
        landscape: true,
      );

      var viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      var dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 52);
      expect(viewport.right, landscapePhone.width);
      expect(dock.right, landscapePhone.width);

      // Flip 180°: cutout moves from left to right (same landscape physicalSize).
      const rightCutout = FakeViewPadding(right: 52);
      tester.view.viewPadding = rightCutout;
      tester.view.padding = rightCutout;
      await tester.pump();

      viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 0);
      expect(viewport.right, landscapePhone.width - 52);
      expect(dock.right, landscapePhone.width - 52);

      // iPhone Dynamic Island (symmetric left & right 59, bottom home indicator 21).
      const dynamicIsland = FakeViewPadding(left: 59, right: 59, bottom: 21);
      tester.view.viewPadding = dynamicIsland;
      tester.view.padding = dynamicIsland;
      await tester.pump();

      viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 59);
      expect(viewport.right, landscapePhone.width - 59);
      expect(viewport.bottom, landscapePhone.height);
      expect(dock.right, landscapePhone.width - 59);
    },
  );

  testWidgets(
    'portrait avoids top cutout and keeps bottom dock above bottom safe area',
    (tester) async {
      await pumpSession(
        tester,
        size: portraitPhone,
        viewPadding: const FakeViewPadding(top: 59, bottom: 34),
        landscape: false,
        platform: TargetPlatform.iOS,
      );

      final viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      final dock = tester.getRect(find.byType(ORSessionDock));
      final opsButton = tester.getRect(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.byIcon(AppIcons.tune),
        ),
      );

      expect(viewport.left, 0);
      expect(viewport.right, portraitPhone.width);
      expect(viewport.top, 59);
      expect(viewport.bottom, lessThanOrEqualTo(dock.top + 0.5));
      expect(dock.bottom, portraitPhone.height);
      expect(dock.height, closeTo(68 + 34, 0.5));
      expect(opsButton.bottom, lessThanOrEqualTo(portraitPhone.height - 34));
    },
  );

  testWidgets(
    'turning off avoidObstructions expands picture to both edges while keeping right dock safe',
    (tester) async {
      await pumpSession(
        tester,
        size: landscapePhone,
        viewPadding: const FakeViewPadding(left: 44, right: 59, bottom: 21),
        landscape: true,
        platform: TargetPlatform.iOS,
      );

      // Initially ON: avoids both left (44) and right (59).
      var viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      var dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 44);
      expect(viewport.right, landscapePhone.width - 59);
      expect(dock.right, landscapePhone.width - 59);

      // Toggle OFF via UI.
      await toggleAvoidObstructionsViaUi(tester);

      viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 0);
      expect(viewport.right, landscapePhone.width);
      expect(viewport.top, 0);
      expect(viewport.bottom, landscapePhone.height);
      // Right dock stays inside the right safe area so Dynamic Island never covers it.
      expect(dock.right, landscapePhone.width - 59);
    },
  );

  testWidgets(
    'turning off avoidObstructions in portrait lets picture reach top edge',
    (tester) async {
      await pumpSession(
        tester,
        size: portraitPhone,
        viewPadding: const FakeViewPadding(top: 59, bottom: 34),
        landscape: false,
        platform: TargetPlatform.iOS,
      );

      expect(
        tester.getRect(find.byKey(const ValueKey('phone-session-viewport'))).top,
        59,
      );

      await toggleAvoidObstructionsViaUi(tester);

      final viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      expect(viewport.top, 0);
      expect(viewport.left, 0);
      expect(viewport.right, portraitPhone.width);
    },
  );

  testWidgets(
    'iPad without cutout has zero extra horizontal or vertical blank space',
    (tester) async {
      await pumpSession(
        tester,
        size: landscapeIPad,
        viewPadding: const FakeViewPadding(bottom: 20),
        landscape: true,
        platform: TargetPlatform.iOS,
      );

      final viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      final dock = tester.getRect(find.byType(ORSessionDock));

      expect(
        viewport,
        Rect.fromLTWH(0, 0, landscapeIPad.width, landscapeIPad.height),
      );
      expect(dock.right, landscapeIPad.width);
    },
  );

  for (final (name, size, radius, panelWidth) in [
    ('phone', landscapePhone, BorderRadius.zero, 310.0),
    ('tablet', landscapeIPad, BorderRadius.circular(28), 360.0),
  ]) {
    testWidgets('landscape $name uses its own dock shape and panel width', (tester) async {
      await pumpSession(
        tester,
        size: size,
        viewPadding: FakeViewPadding.zero,
        landscape: true,
      );
      final dock = find.byType(ORSessionDock);
      final glass = tester.widget<ORSessionGlass>(
        find.descendant(of: dock, matching: find.byType(ORSessionGlass)),
      );
      expect(glass.borderRadius, radius);
      await tester.tap(find.descendant(of: dock, matching: find.byIcon(AppIcons.tune)));
      await tester.pumpAndSettle();
      final panel = find.byKey(const ValueKey('operations-side'));
      expect(tester.getSize(panel).width, panelWidth);
      // A floating tablet panel keeps clear of the dock and the screen edges.
      final gap = name == 'tablet' ? ORSpace.md : 0.0;
      final panelRect = tester.getRect(panel);
      expect(tester.getRect(dock).left - panelRect.right, gap);
      expect(panelRect.top, gap);
      expect(size.height - panelRect.bottom, gap);
      final clip = tester.widget<ClipRRect>(
        find.ancestor(of: panel, matching: find.byType(ClipRRect)).first,
      );
      // The panel's edge beside the dock is rounded exactly when the dock is.
      expect((clip.borderRadius as BorderRadius).topRight, radius.topRight);
      expect((clip.borderRadius as BorderRadius).bottomRight, radius.bottomRight);
    });
  }

  testWidgets('portrait tablet floats the panel above the bottom dock', (tester) async {
    const size = Size(800, 1280);
    await pumpSession(
      tester,
      size: size,
      viewPadding: const FakeViewPadding(bottom: 20),
      landscape: false,
    );
    await tester.tap(
      find.descendant(of: find.byType(ORSessionDock), matching: find.byIcon(AppIcons.tune)),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('operations-side')), findsNothing);
    final list = find.byKey(const ValueKey('session-panel-controls'));
    final panel = tester.getRect(
      find.ancestor(of: list, matching: find.byType(BackdropFilter)).first,
    );
    final dock = tester.getRect(find.byType(ORSessionDock));
    expect(dock.top - panel.bottom, ORSpace.md);
    expect(panel.center.dx, size.width / 2);
    // The quick buttons share the whole width.
    final tiles = find.descendant(of: list, matching: find.byType(ORActionTile));
    expect(tester.getRect(tiles.first).left - panel.left, ORSpace.md);
    expect(panel.right - tester.getRect(tiles.last).right, ORSpace.md);
    // Tapping the dock closes the panel.
    await tester.tapAt(dock.center);
    await tester.pumpAndSettle();
    expect(list, findsNothing);
  });

  testWidgets(
    'iOS single-side Dynamic Island avoids only island edge, flushes dock and vk-pill to bezels, and expands fullscreen on pinch zoom',
    (tester) async {
      const nativeChannel = MethodChannel('openremote_native');
      final messenger = tester.binding.defaultBinaryMessenger;
      var currentCutout = <String, double>{
        'left': 62,
        'top': 0,
        'right': 0,
        'bottom': 0,
      };
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        if (call.method == 'displayCutoutInsets') return currentCutout;
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(nativeChannel, null);
        OpenRemoteNative.displayCutout.value = null;
      });

      const iphone16Pro = Size(874, 402);
      await pumpSession(
        tester,
        size: iphone16Pro,
        viewPadding: const FakeViewPadding(left: 62, right: 62, bottom: 21),
        landscape: true,
        platform: TargetPlatform.iOS,
      );

      // 1.0x: only LEFT Dynamic Island avoided; right edge goes all the way to 874;
      // right dock flushes directly to right bezel (0 pt); left vk-pill flushes
      // to left bezel (0 pt) and stays vertically clear of the middle Dynamic Island.
      var viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      var dock = tester.getRect(find.byType(ORSessionDock));
      final vkPill = tester.getRect(find.byKey(const ValueKey('vk-pill')));
      final basePicture = tester.getRect(find.byType(ORWallpaper));
      expect(viewport.left, 62);
      expect(viewport.right, iphone16Pro.width);
      expect(dock.right, closeTo(iphone16Pro.width, 0.5));
      expect(vkPill.left, closeTo(0, 0.5));
      expect(vkPill.bottom, lessThanOrEqualTo(iphone16Pro.height / 2 - 64));
      expect(basePicture.left, greaterThanOrEqualTo(62 - 0.5));
      expect(basePicture.right, lessThanOrEqualTo(iphone16Pro.width + 0.5));

      // Pinch-zoom in (>1.5x): picture expands seamlessly across the entire
      // physical stage (0..874) with NO viewport hard-clip at left=62!
      final stageCenter = iphone16Pro.center(Offset.zero);
      final g1 = await tester.startGesture(stageCenter - const Offset(40, 0));
      final g2 = await tester.startGesture(stageCenter + const Offset(40, 0));
      await tester.pump();
      await g1.moveBy(const Offset(-100, 0));
      await g2.moveBy(const Offset(100, 0));
      await tester.pump();
      await g1.up();
      await g2.up();
      await tester.pumpAndSettle();

      final zoomedPicture = tester.getRect(find.byType(ORWallpaper));
      expect(zoomedPicture.width, greaterThan(iphone16Pro.width));
      expect(zoomedPicture.left, lessThanOrEqualTo(0.5));
      expect(zoomedPicture.right, greaterThanOrEqualTo(iphone16Pro.width - 0.5));

      // 180° flip pushed from iOS native channel: Dynamic Island moves to RIGHT!
      currentCutout = {'left': 0, 'top': 0, 'right': 62, 'bottom': 0};
      await messenger.handlePlatformMessage(
        nativeChannel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('displayCutoutInsetsChanged', currentCutout),
        ),
        (_) {},
      );
      await tester.pump();
      viewport = tester.getRect(
        find.byKey(const ValueKey('phone-session-viewport')),
      );
      dock = tester.getRect(find.byType(ORSessionDock));
      expect(viewport.left, 0);
      expect(viewport.right, iphone16Pro.width - 62);
      expect(dock.right, closeTo(iphone16Pro.width - 62, 0.5));

      // Hide toolbar, open VK editor: top bar clears curved left corner (>= 28 pt)
      // and expands right up to the right Dynamic Island (not wasting hidden dock width).
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.byIcon(AppIcons.doubleArrowRight),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey('vk-pill')));
      await tester.pumpAndSettle();
      final cancelBtn = tester.getRect(find.byKey(const ValueKey('vk-cancel')));
      final saveBtn = tester.getRect(find.byKey(const ValueKey('vk-save')));
      expect(cancelBtn.left, greaterThanOrEqualTo(28));
      expect(iphone16Pro.width - saveBtn.right, lessThan(80));
    },
  );

  testWidgets(
    'mobile stats HUD hugs screen edge on non-cutout side, flushes to left cutout, and tucks under portrait status bar',
    (tester) async {
      Future<void> enableStats() async {
        if (find.byType(ORStatsOverlay).evaluate().isNotEmpty) return;
        await tester.tap(
          find.descendant(
            of: find.byType(ORSessionDock),
            matching: find.byIcon(AppIcons.tune),
          ),
        );
        await tester.pumpAndSettle();
        final controls = find.byKey(const ValueKey('session-panel-controls'));
        final more = find.descendant(of: controls, matching: find.text('More'));
        if (more.hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            more.hitTestable(),
            140,
            scrollable: find
                .descendant(of: controls, matching: find.byType(Scrollable))
                .first,
          );
          await tester.pumpAndSettle();
        }
        await tester.tap(more);
        await tester.pumpAndSettle();
        final morePanel = find.byKey(const ValueKey('session-panel-more'));
        final advanced = find.descendant(
          of: morePanel,
          matching: find.text('Advanced options'),
        );
        if (advanced.hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            advanced.hitTestable(),
            140,
            scrollable: find
                .descendant(of: morePanel, matching: find.byType(Scrollable))
                .first,
          );
          await tester.pumpAndSettle();
        }
        await tester.tap(advanced);
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.monitor_heart_outlined));
        await tester.pumpAndSettle();
        // Close panel
        await tester.tap(
          find.descendant(
            of: find.byType(ORSessionDock),
            matching: find.byIcon(AppIcons.tune),
          ),
        );
        await tester.pumpAndSettle();
      }

      // 1. Landscape with left cutout (Android/iPhone): flush to left cutout, 4 pt from top.
      await pumpSession(
        tester,
        size: landscapePhone,
        viewPadding: const FakeViewPadding(left: 44),
        landscape: true,
      );
      await enableStats();
      var hud = tester.getRect(find.byType(ORStatsOverlay));
      expect(hud.left, closeTo(44, 0.5));
      expect(hud.top, closeTo(ORSpace.xs, 0.5));

      // 2. Flip 180° (cutout on right, no left cutout on curved phone): 12 pt left, 4 pt top.
      const rightCutout = FakeViewPadding(right: 44);
      tester.view.viewPadding = rightCutout;
      tester.view.padding = rightCutout;
      await tester.pump();
      hud = tester.getRect(find.byType(ORStatsOverlay));
      expect(hud.left, closeTo(12, 0.5));
      expect(hud.top, closeTo(ORSpace.xs, 0.5));

      // 3. Flat tablet / no cutout: 4 pt left, 4 pt top.
      await pumpSession(
        tester,
        size: landscapeIPad,
        viewPadding: const FakeViewPadding(bottom: 20),
        landscape: true,
        platform: TargetPlatform.iOS,
      );
      await enableStats();
      hud = tester.getRect(find.byType(ORStatsOverlay));
      expect(hud.left, closeTo(ORSpace.xs, 0.5));
      expect(hud.top, closeTo(ORSpace.xs, 0.5));

      // 4. Portrait phone: 4 pt left, status bar + 4 pt top.
      await pumpSession(
        tester,
        size: portraitPhone,
        viewPadding: const FakeViewPadding(top: 59, bottom: 34),
        landscape: false,
        platform: TargetPlatform.iOS,
      );
      await enableStats();
      hud = tester.getRect(find.byType(ORStatsOverlay));
      expect(hud.left, closeTo(ORSpace.xs, 0.5));
      expect(hud.top, closeTo(59 + ORSpace.xs, 0.5));
    },
  );
}
