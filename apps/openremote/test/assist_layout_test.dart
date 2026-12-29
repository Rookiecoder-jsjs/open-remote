// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/main.dart';
import 'package:openremote_app/pages/assist.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'text_fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTextFonts();
    await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
          rootBundle.load('packages/cupertino_icons/assets/CupertinoIcons.ttf'),
        ))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  Future<AssistSettings> pumpAssist(
    WidgetTester tester, {
    required Size size,
    required Locale locale,
    String? verifyMode,
    String? fixedPassword,
  }) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    AppState.demoMode = true;
    addTearDown(() => AppState.demoMode = false);

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const OpenRemoteApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('开始协助').first);
    await tester.pumpAndSettle();

    final state = AppScope.of(tester.element(find.byType(AssistPage)));
    state.appearance.locale = locale;
    await state.updateAssistSettings(
      enabled: true,
      verifyMode: verifyMode,
      fixedPassword: fixedPassword,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining(locale.languageCode == 'zh'
        ? '可直接控制本机和读写文件'
        : 'without further approval'), findsOneWidget);
    return state.assistSettings!;
  }

  for (final locale in const [Locale('zh'), Locale('en')]) {
    final zh = locale.languageCode == 'zh';
    final tag = zh ? 'zh' : 'en';

    testWidgets('Assist explains local confirmation when enabled ($tag)', (tester) async {
      await pumpAssist(tester, size: const Size(1024, 720), locale: locale);
      final state = AppScope.of(tester.element(find.byType(AssistPage)));
      await state.setRequireApproval(true);
      await tester.pumpAndSettle();
      expect(find.textContaining(zh ? '仍需你在本机接受' : 'needs your approval'), findsOneWidget);
      expect(find.textContaining(zh ? '可直接控制本机' : 'without further approval'), findsNothing);
    });

    testWidgets(
      'Assist wide breakpoint ($tag): two-column row, aligned ID/code, inline actions & tooltips',
      (tester) async {
        final settings = await pumpAssist(
          tester,
          size: const Size(1280, 720),
          locale: locale,
        );

        final thisCard = find.byType(ORCard).first;
        final partnerCard = find.byType(ORCard).at(1);
        final cardRect = tester.getRect(thisCard);

        final idFinder = find.text(formatAssistId(settings.assistId));
        final codeFinder = find.text(settings.tempCode);
        final copyLabel = zh ? '复制并分享' : 'Copy & share';
        final copyFinder = find.widgetWithText(ORButton, copyLabel);

        expect(idFinder, findsOneWidget);
        expect(codeFinder, findsOneWidget);
        expect(copyFinder, findsOneWidget);

        final idRect = tester.getRect(idFinder);
        final codeRect = tester.getRect(codeFinder);
        final copyRect = tester.getRect(copyFinder);

        // Two-column row: ID left of code, aligned on the same baseline & size.
        expect(idRect.right, lessThan(codeRect.left));
        expect(idRect.top, closeTo(codeRect.top, 1.0));
        expect(idRect.height, closeTo(codeRect.height, 1.0));
        expect(
          tester.widget<EditableText>(idFinder).style.fontSize,
          tester.widget<EditableText>(codeFinder).style.fontSize,
        );

        // Inline actions align vertically with the code and keep card padding.
        expect(copyRect.left, greaterThan(codeRect.right));
        expect(copyRect.center.dy, closeTo(codeRect.center.dy, 4.0));
        expect(copyRect.right, lessThanOrEqualTo(cardRect.right - ORSpace.xl + 1.0));

        // Icon tooltips for hide/show, refresh, settings.
        final hideTip = zh ? '隐藏验证码' : 'Hide code';
        final showTip = zh ? '显示验证码' : 'Show code';
        final refreshTip = zh ? '刷新验证码' : 'Refresh code';
        final settingsTip = zh ? '设置' : 'Settings';
        expect(find.byTooltip(hideTip), findsOneWidget);
        expect(find.byTooltip(refreshTip), findsOneWidget);
        expect(find.byTooltip(settingsTip), findsOneWidget);

        await tester.tap(find.byTooltip(hideTip));
        await tester.pump();
        expect(find.byTooltip(showTip), findsOneWidget);
        expect(find.text('••••••••'), findsOneWidget);

        // Partner card inputs stay side-by-side at wide width.
        final fields = find.descendant(
          of: partnerCard,
          matching: find.byType(ORTextField),
        );
        expect(fields, findsNWidgets(2));
        final f0 = tester.getRect(fields.at(0));
        final f1 = tester.getRect(fields.at(1));
        expect(f0.top, closeTo(f1.top, 1.0));
        expect(f0.right, lessThan(f1.left));
      },
    );

    testWidgets(
      'Assist medium breakpoint ($tag): actions move to second row with balanced caption, no overflow',
      (tester) async {
        final settings = await pumpAssist(
          tester,
          size: const Size(1020, 675),
          locale: locale,
          verifyMode: AssistSettings.verifyAllowNoCode,
          fixedPassword: 'example-only',
        );

        final thisCard = find.byType(ORCard).first;
        final partnerCard = find.byType(ORCard).at(1);
        final cardRect = tester.getRect(thisCard);

        final idRect = tester.getRect(find.text(formatAssistId(settings.assistId)));
        final codeRect = tester.getRect(find.text(settings.tempCode));
        final copyLabel = zh ? '复制并分享' : 'Copy & share';
        final copyFinder = find.widgetWithText(ORButton, copyLabel);
        expect(copyFinder, findsOneWidget);
        final copyRect = tester.getRect(copyFinder);

        final notePrefix = zh ? '每次远控结束刷新' : 'Refreshes after each session';
        final noteFinder = find.textContaining(notePrefix);
        expect(noteFinder, findsOneWidget);
        final noteRect = tester.getRect(noteFinder);

        // Row 1: ID and code sit side-by-side on the same baseline.
        expect(idRect.right, lessThan(codeRect.left));
        expect(idRect.top, closeTo(codeRect.top, 1.0));

        // Row 2: actions sit below code, sharing the row with the refresh note.
        expect(copyRect.top, greaterThan(codeRect.bottom));
        expect(noteRect.center.dy, closeTo(copyRect.center.dy, 6.0));
        expect(noteRect.right, lessThan(copyRect.left));
        expect(copyRect.right, lessThanOrEqualTo(cardRect.right - ORSpace.xl + 1.0));

        // Partner card inputs stay side-by-side at medium width (innerW >= 540).
        final fields = find.descendant(
          of: partnerCard,
          matching: find.byType(ORTextField),
        );
        final f0 = tester.getRect(fields.at(0));
        final f1 = tester.getRect(fields.at(1));
        expect(f0.top, closeTo(f1.top, 1.0));
        expect(f0.right, lessThan(f1.left));
      },
    );

    testWidgets(
      'Assist narrow breakpoint ($tag): vertical stack, icon-only copy with tooltip, stacked partner fields',
      (tester) async {
        final settings = await pumpAssist(
          tester,
          size: const Size(820, 720),
          locale: locale,
          verifyMode: AssistSettings.verifyAllowNoCode,
        );

        // Verify both macOS minSize (820) and tighter tablet/desktop width (680).
        for (final size in const [Size(820, 720), Size(680, 720)]) {
          tester.view.physicalSize = size;
          await tester.pumpAndSettle();

          final thisCard = find.byType(ORCard).first;
          final partnerCard = find.byType(ORCard).at(1);
          final cardRect = tester.getRect(thisCard);

          final idFinder = find.text(formatAssistId(settings.assistId));
          final codeFinder = find.text(settings.tempCode);
          final idRect = tester.getRect(idFinder);
          final codeRect = tester.getRect(codeFinder);

          // Stacked vertically, single-line display values, consistent font size.
          expect(codeRect.top, greaterThan(idRect.bottom));
          expect(idRect.height, lessThan(52));
          expect(codeRect.height, lessThan(52));
          expect(
            tester.widget<EditableText>(idFinder).style.fontSize,
            tester.widget<EditableText>(codeFinder).style.fontSize,
          );

          // Copy & share collapses to icon-only ORIconButton with tooltip.
          final copyLabel = zh ? '复制并分享' : 'Copy & share';
          expect(find.widgetWithText(ORButton, copyLabel), findsNothing);
          final copyIcon = find.byTooltip(copyLabel);
          expect(copyIcon, findsOneWidget);
          final copyIconRect = tester.getRect(copyIcon);
          expect(
            copyIconRect.right,
            lessThanOrEqualTo(cardRect.right - ORSpace.xl + 1.0),
          );

          // Partner card inputs stack vertically without crowding placeholders.
          final fields = find.descendant(
            of: partnerCard,
            matching: find.byType(ORTextField),
          );
          expect(fields, findsNWidgets(2));
          final f0 = tester.getRect(fields.at(0));
          final f1 = tester.getRect(fields.at(1));
          expect(f1.top, greaterThan(f0.bottom));
          expect(f0.left, closeTo(f1.left, 1.0));
          expect(f0.width, closeTo(f1.width, 1.0));
        }
      },
    );
  }
}
