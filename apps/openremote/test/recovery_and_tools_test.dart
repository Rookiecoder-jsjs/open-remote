// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:openremote_app/main.dart';
import 'package:openremote_app/pages/device_tools.dart';
import 'package:openremote_app/pages/login.dart';
import 'package:openremote_app/state.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _settleRequest(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 40)),
  );
  await tester.pumpAndSettle();
}

Future<void> _openLogin(WidgetTester tester, {bool desktop = false}) async {
  expect(find.text('随时连接你的设备'), findsOneWidget);
  expect(find.byType(LoginForm), findsNothing);
  if (desktop) {
    await tester.tap(find.byTooltip('账号').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即登录'));
  } else {
    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('点击登录'));
  }
  await tester.pumpAndSettle();
  expect(find.byType(LoginForm), findsOneWidget);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppState.demoMode = false;
  });
  tearDown(() => AppState.demoMode = false);

  for (final (device, label) in [
    ('MacBook Air', '远程唤醒'),
    ('HOME-GAMING', '远程开机'),
  ]) {
    testWidgets('wake label follows $device in shortcuts and tools', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'device.tools.desktop': [DeviceTool.wake.name],
      });
      AppState.demoMode = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1024, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const OpenRemoteApp());
      await tester.pumpAndSettle();
      await tester.tap(find.text(device).first);
      await tester.pumpAndSettle();
      final bar = find.byType(ORActionBar);
      expect(find.descendant(of: bar, matching: find.text(label)), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: bar,
          matching: find.byIcon(ORDeviceCenterIcons.gridView),
        ),
      );
      await tester.pumpAndSettle();
      final wake = find.byKey(const ValueKey(DeviceTool.wake));
      expect(find.descendant(of: wake, matching: find.text(label)), findsOneWidget);
    });
  }

  testWidgets('phone checks an edited server before saving it', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const oldServer = 'https://old.example.com';
    const newServer = 'https://new.example.com';
    SharedPreferences.setMockInitialValues({'connection.server': oldServer});
    final hosts = <String>[];
    final client = OpenRemoteClient(
      httpClient: MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/healthz');
        expect(request.headers['Authorization'], isNull);
        hosts.add(request.url.host);
        return request.url.host == 'new.example.com'
            ? http.Response('ok\n', 200)
            : http.Response('<html>another site</html>', 200);
      }),
    );

    await tester.pumpWidget(OpenRemoteApp(client: client));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.bolt_rounded), findsNothing);
    await _openLogin(tester);

    final state = AppScope.of(tester.element(find.byType(LoginForm)));
    await tester.tap(find.text('更改'));
    await tester.pumpAndSettle();
    expect(find.byType(ORDialog), findsNothing);
    final page = find.ancestor(
      of: find.widgetWithText(ORTopBar, '服务器地址'),
      matching: find.byType(Scaffold),
    );
    expect(page, findsOneWidget);
    final orField = find.descendant(of: page, matching: find.byType(ORTextField));
    final field = find.descendant(of: orField, matching: find.byType(TextField));
    final testConnection = find.text('检测');
    tester.view.physicalSize = const Size(320, 568);
    await tester.pumpAndSettle();
    expect(find.descendant(of: orField, matching: testConnection), findsOneWidget);
    expect(tester.getCenter(testConnection).dy, closeTo(tester.getCenter(orField).dy, 1));
    expect(tester.getRect(orField).contains(tester.getCenter(testConnection)), isTrue);

    await tester.enterText(field, 'http://public.example.com');
    await tester.tap(testConnection);
    await _settleRequest(tester);
    expect(find.text('服务器地址无效。公网地址需使用 https'), findsOneWidget);
    expect(hosts, isEmpty);

    await tester.enterText(field, 'https://another.example.com');
    await tester.tap(testConnection);
    await _settleRequest(tester);
    expect(find.text('服务器响应异常，请核对开源远控地址。'), findsOneWidget);
    expect(hosts, ['another.example.com']);

    await tester.enterText(field, newServer);
    await tester.tap(testConnection);
    await _settleRequest(tester);
    expect(find.text('开源远控服务器可用'), findsOneWidget);
    expect(hosts, ['another.example.com', 'new.example.com']);
    expect(state.server, oldServer);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ORTopBar, '服务器地址'), findsNothing);
    expect(find.byType(LoginForm), findsOneWidget);
    expect(state.server, newServer);
    expect((await SharedPreferences.getInstance()).getString('connection.server'), newServer);
  });

  testWidgets('phone offers server recovery for a connection failure', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'connection.server': 'https://old.example.com'});
    final client = OpenRemoteClient(
      httpClient: MockClient((request) async => throw http.ClientException('offline')),
    );

    await tester.pumpWidget(OpenRemoteApp(client: client));
    await tester.pumpAndSettle();
    await _openLogin(tester);
    final form = find.byType(LoginForm);
    final fields = find.descendant(of: form, matching: find.byType(TextField));
    await tester.enterText(fields.at(0), 'alice@example.com');
    await tester.enterText(fields.at(1), 'test-password');
    await tester.pump();
    await tester.tap(find.descendant(of: form, matching: find.text('登录')));
    await _settleRequest(tester);

    expect(find.textContaining('无法连接服务器'), findsOneWidget);
    await tester.tap(find.text('重新配置服务器'));
    await tester.pumpAndSettle();
    expect(find.byType(ORDialog), findsNothing);
    final page = find.ancestor(
      of: find.widgetWithText(ORTopBar, '服务器地址'),
      matching: find.byType(Scaffold),
    );
    expect(page, findsOneWidget);
    final field = find.descendant(of: page, matching: find.byType(TextField));
    expect(tester.widget<TextField>(field).controller!.text, 'https://old.example.com');
    await tester.tap(find.text('检测'));
    await _settleRequest(tester);
    expect(find.descendant(of: page, matching: find.textContaining('无法连接服务器')), findsOneWidget);
  });

  for (final (name, size) in [
    ('desktop', const Size(1280, 820)),
    ('phone', const Size(390, 844)),
  ]) {
    testWidgets('$name resets a password and returns to sign-in', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = name == 'desktop'
          ? TargetPlatform.linux
          : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      const email = 'alice@example.com';
      const newPassword = 'new-password';
      const png =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
      var resets = 0;
      var codeRequests = 0;
      http.Response json(Object body, [int status = 200]) => http.Response(
        jsonEncode(body),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
      final client = OpenRemoteClient(
        httpClient: MockClient((request) async {
          switch (request.url.path) {
            case '/api/accounts/captcha':
              return json({
                'id': '1' * 32,
                'image': png,
                'expires': expires,
              }, 201);
            case '/api/accounts/password/reset/code':
              codeRequests++;
              expect(jsonDecode(request.body), {
                'email': email,
                'captchaId': '1' * 32,
                'captchaCode': 'AB3D',
              });
              return json({'expires': expires, 'cooldown': 60});
            case '/api/accounts/password/reset':
              final body = jsonDecode(request.body);
              expect(body['email'], email);
              expect(body['password'], newPassword);
              resets++;
              return body['code'] == '654321'
                  ? http.Response('', 204)
                  : json({'error': '邮箱验证码错误或已过期'}, 400);
            case '/api/accounts/login':
              expect(jsonDecode(request.body)['password'], newPassword);
              return json({
                'user': email,
                'token': 'a' * 64,
                'expires': expires,
              });
            case '/api/account/devices':
            case '/api/account/favorites':
              return json([]);
            case '/api/account':
              return json({
                'user': email,
                'expires': expires,
                'devices': 0,
                'deviceLimit': 64,
              });
            default:
              return http.Response('', 404);
          }
        }),
      );
      await tester.pumpWidget(OpenRemoteApp(client: client));
      await tester.pumpAndSettle();
      final state = AppScope.of(tester.element(find.text('随时连接你的设备')));
      await tester.runAsync(
        () => state.setServer('relay.example.com', save: false),
      );
      await tester.pumpAndSettle();
      await _openLogin(tester, desktop: name == 'desktop');
      final form = find.byType(LoginForm);
      final fields = find.descendant(
        of: form,
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.first, email);
      await tester.tap(find.text('忘记密码'));
      await tester.pumpAndSettle();
      expect(find.text('找回密码'), findsOneWidget);
      expect(tester.widget<TextField>(fields.first).controller?.text, email);
      await tester.tap(find.text('获取验证码'));
      await _settleRequest(tester);
      final captcha = find.descendant(
        of: find.byType(ORDialog).last,
        matching: find.byType(TextField),
      );
      await tester.enterText(captcha, 'AB3D');
      await tester.pump();
      await tester.tap(find.text('发送验证码'));
      await _settleRequest(tester);
      expect(codeRequests, 1);
      expect(find.textContaining('如果 $email 已注册'), findsOneWidget);

      final submit = find.text('重置密码');
      await tester.enterText(fields.at(1), '123456');
      await tester.enterText(fields.at(2), newPassword);
      await tester.enterText(fields.at(3), 'not-matching');
      await tester.pump();
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text('两次输入的密码不一致'), findsOneWidget);
      expect(resets, 0);
      await tester.enterText(fields.at(3), newPassword);
      await tester.pump();
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await _settleRequest(tester);
      expect(find.text('邮箱验证码错误或已过期'), findsOneWidget);
      await tester.enterText(fields.at(1), '654321');
      await tester.pump();
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await _settleRequest(tester);
      expect(resets, 2);
      expect(find.text('密码已重置，请用新密码登录'), findsOneWidget);
      expect(client.signedIn, isFalse);
      expect(tester.widget<TextField>(fields.first).controller?.text, email);
      expect(tester.widget<TextField>(fields.at(1)).controller?.text, isEmpty);
      await tester.enterText(fields.at(1), newPassword);
      await tester.pump();
      await tester.tap(find.descendant(of: form, matching: find.text('登录')));
      await _settleRequest(tester);
      expect(client.signedIn, isTrue);
      await tester.runAsync(state.refreshDevices);
      await tester.pumpAndSettle();
      await tester.runAsync(state.signOut);
      // Advance fake time past the pending native device-details timeout.
      // A settled frame alone does not drain the sign-in presence probe.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('$name opens tools, saves the order and enters view mode', (
      tester,
    ) async {
      AppState.demoMode = true;
      debugDefaultTargetPlatformOverride = name == 'desktop'
          ? TargetPlatform.windows
          : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const OpenRemoteApp());
      await tester.pumpAndSettle();
      await tester.tap(find.text('WIN-OFFICE-PC').first);
      await tester.pumpAndSettle();
      final bar = find.byType(ORActionBar);
      final more = find.descendant(
        of: bar,
        matching: find.byIcon(ORDeviceCenterIcons.gridView),
      );
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('更多工具'), findsWidgets);
      expect(find.byKey(const ValueKey(DeviceTool.restart)), findsOneWidget);
      expect(find.byKey(const ValueKey(DeviceTool.shutdown)), findsOneWidget);
      expect(
        find.byKey(const ValueKey(DeviceTool.wake)),
        name == 'desktop' ? findsOneWidget : findsNothing,
      );
      expect(
        find.byKey(const ValueKey(DeviceTool.portMapping)),
        name == 'desktop' ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.text('调整顺序'));
      await tester.pumpAndSettle();
      tester
          .widget<ReorderableListView>(find.byType(ReorderableListView))
          .onReorderItem!(1, 0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      final saved = (await SharedPreferences.getInstance()).getStringList(
        'device.tools.$name',
      );
      expect(saved?.first, DeviceTool.watch.name);
      final viewRow = find.byKey(const ValueKey(DeviceTool.watch));
      await tester.tap(viewRow);
      await tester.pumpAndSettle();
      expect(find.byType(ORDeviceHeroCard), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      'phone more tools page omits duplicated status-bar gap on ${platform.name}',
      (tester) async {
        AppState.demoMode = true;
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
        tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(const OpenRemoteApp());
        await tester.pumpAndSettle();
        await tester.tap(find.text('WIN-OFFICE-PC').first);
        await tester.pumpAndSettle();
        final more = find.descendant(
          of: find.byType(ORActionBar),
          matching: find.byIcon(ORDeviceCenterIcons.gridView),
        );
        await tester.tap(more);
        await tester.pumpAndSettle();

        final appBar = tester.getRect(find.byType(AppBar).last);
        final firstTool = tester.getRect(
          find.byKey(const ValueKey(DeviceTool.files)),
        );
        expect(firstTool.top - appBar.bottom, closeTo(ORSpace.md, 0.5));
        final reorder = find.descendant(
          of: find.byType(AppBar).last,
          matching: find.widgetWithText(ORButton, '调整顺序'),
        );
        expect(390 - tester.getRect(reorder).right, closeTo(ORSpace.lg, 0.5));

        await tester.tap(find.text('调整顺序'));
        await tester.pumpAndSettle();
        final firstToolEditing = tester.getRect(
          find.byKey(const ValueKey(DeviceTool.files)).first,
        );
        expect(firstToolEditing.top - appBar.bottom, closeTo(ORSpace.md, 0.5));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
