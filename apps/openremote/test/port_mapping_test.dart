// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/main.dart';
import 'package:openremote_app/pages/device_tools.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  await tester.pump();
  for (var attempt = 0; attempt < 100 && !ready(); attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(ready(), isTrue);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Windows manages independent device port mappings', (
    tester,
  ) async {
    AppState.demoMode = false;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const server = 'http://127.0.0.1:1';
    final mainDevice = 'b' * 32;
    final secondDevice = 'c' * 32;
    final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1800;
    SharedPreferences.setMockInitialValues({
      'connection.server': server,
      'connection.session': jsonEncode(
        StoredSession(
          server: server,
          user: 'alice@example.com',
          token: 'a' * 64,
          expires: expires,
        ).toJson(),
      ),
      'device.id': 'd' * 32,
    });

    final requestedPorts = <int>[];
    final closedTickets = <String>[];
    final firstApproval = Completer<void>();
    final firstTicket = '1' * 32;
    final secondTicket = '2' * 32;
    final replacementTicket = '3' * 32;
    http.Response json(Object value, [int status = 200]) => http.Response(
      jsonEncode(value),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
    Map<String, Object> device(String id, String name) => {
      'id': id,
      'name': name,
      'platform': 'windows',
      'online': true,
      'busy': false,
      'accepts': true,
      'tools': true,
    };
    final client = OpenRemoteClient(
      httpClient: MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/account/devices') {
          return json([
            device(mainDevice, 'Dev PC'),
            device(secondDevice, 'Other PC'),
          ]);
        }
        if (path.endsWith('/quick-launch')) {
          return json({'version': '', 'items': []});
        }
        if (path == '/api/account/devices/$mainDevice/tools') {
          expect(request.method, 'POST');
          final data = jsonDecode(request.body) as Map<String, dynamic>;
          expect(data['operation'], 'map');
          final port = data['port'] as int;
          requestedPorts.add(port);
          if (port == 3000) await firstApproval.future;
          if (port == 3001) return json({'error': '接收设备拒绝了请求'}, 403);
          return json({
            'id': switch (port) {
              3000 => firstTicket,
              3002 => secondTicket,
              _ => replacementTicket,
            },
            'expires': expires,
          }, 201);
        }
        if (path.startsWith('/api/account/tools/tunnels/')) {
          expect(request.method, 'DELETE');
          closedTickets.add(request.url.pathSegments.last);
        }
        return http.Response('', 204);
      }),
    );

    await tester.pumpWidget(OpenRemoteApp(client: client));
    final more = find.descendant(
      of: find.byType(ORActionBar),
      matching: find.byIcon(ORDeviceCenterIcons.gridView),
    );
    final tool = find.byKey(const ValueKey(DeviceTool.portMapping));
    final list = find.widgetWithText(ORDialog, '端口映射');
    final toggle = find.descendant(of: list, matching: find.byType(ORSwitch));

    Future<void> openMappings(String deviceName) async {
      await tester.tap(find.text(deviceName).first);
      await _waitFor(
        tester,
        () =>
            more.evaluate().isNotEmpty &&
            find.byType(ORLoading).evaluate().isEmpty,
      );
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(tool);
      await tester.pumpAndSettle();
    }

    Future<void> menu(int row, String label) async {
      final menus = find.descendant(of: list, matching: find.byTooltip('更多'));
      await tester.tap(menus.at(row));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    Future<void> closeMappings() async {
      await tester.tap(
        find.descendant(of: list, matching: find.byTooltip('关闭')),
      );
      await tester.pumpAndSettle();
    }

    await _waitFor(tester, () => find.text('Dev PC').evaluate().isNotEmpty);
    await openMappings('Dev PC');
    expect(find.text('暂无映射规则'), findsOneWidget);
    await tester.tap(find.descendant(of: list, matching: find.text('添加')));
    await tester.pumpAndSettle();
    expect(find.text('127.0.0.1'), findsOneWidget);
    final fields = find.descendant(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is ORDialog &&
            (widget.title == '添加映射规则' || widget.title == '编辑映射规则'),
      ),
      matching: find.byType(TextField),
    );
    final save = find.widgetWithText(ORButton, '保存后立即启用');
    Future<void> submit() async {
      await tester.pump();
      await tester.tap(save);
    }

    await tester.enterText(fields.at(0), 'Development server');
    await tester.enterText(fields.at(2), '65536');
    await tester.pump();
    expect(tester.widget<ORButton>(save).onPressed, isNull);
    await tester.enterText(fields.at(2), '3000');
    await submit();
    await _waitFor(tester, () => requestedPorts.length == 1);
    expect(find.text('正在启用'), findsOneWidget);
    firstApproval.complete();
    await _waitFor(tester, () => find.text('已启用').evaluate().length == 1);
    expect(tester.widget<ORSwitch>(toggle.first).value, isTrue);
    final portText = tester
        .widget<SelectableText>(
          find
              .descendant(of: list, matching: find.byType(SelectableText))
              .first,
        )
        .data!;
    final localPort = int.parse(portText.split(':').last);
    await tester.runAsync(() async {
      await expectLater(
        ServerSocket.bind(InternetAddress.loopbackIPv4, localPort),
        throwsA(isA<SocketException>()),
      );
    });

    await menu(0, '创建副本');
    expect(tester.widget<TextField>(fields.at(1)).controller!.text, isEmpty);
    expect(tester.widget<TextField>(fields.at(2)).controller!.text, '3000');
    await tester.enterText(fields.at(1), localPort.toString());
    await submit();
    final portError = find.textContaining('无法监听本地端口');
    await _waitFor(tester, () => portError.evaluate().isNotEmpty);
    expect(requestedPorts, [3000]);
    expect(find.text('已启用'), findsOneWidget);

    await menu(1, '编辑映射规则');
    await tester.enterText(fields.at(1), '');
    await tester.enterText(fields.at(2), '3001');
    await submit();
    final refused = find.text('接收设备拒绝了请求');
    await _waitFor(tester, () => refused.evaluate().isNotEmpty);
    expect(find.text('已启用'), findsOneWidget);

    await menu(1, '编辑映射规则');
    await tester.enterText(fields.at(2), '3002');
    await submit();
    await _waitFor(tester, () => find.text('已启用').evaluate().length == 2);
    expect(requestedPorts, [3000, 3001, 3002]);

    await menu(1, '编辑映射规则');
    await tester.enterText(fields.at(2), '3003');
    await submit();
    await _waitFor(
      tester,
      () =>
          closedTickets.contains(secondTicket) &&
          find.textContaining('127.0.0.1:3003').evaluate().isNotEmpty &&
          find.text('已启用').evaluate().length == 2,
    );
    expect(requestedPorts, [3000, 3001, 3002, 3003]);

    await tester.tap(toggle.first);
    await _waitFor(
      tester,
      () =>
          closedTickets.contains(firstTicket) &&
          find.text('已停用').evaluate().isNotEmpty,
    );
    expect(find.text('已停用'), findsOneWidget);
    expect(tester.widget<ORSwitch>(toggle.last).value, isTrue);
    await tester.runAsync(() async {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        localPort,
      );
      await socket.close();
    });

    await closeMappings();
    await _waitFor(tester, () => closedTickets.contains(replacementTicket));
    await openMappings('Dev PC');
    expect(find.text('Development server'), findsOneWidget);
    expect(find.text('Development server（副本）'), findsOneWidget);
    expect(find.text('已停用'), findsNWidgets(2));
    await menu(1, '删除');
    await closeMappings();
    await openMappings('Other PC');
    expect(find.text('暂无映射规则'), findsOneWidget);
    await closeMappings();
    await openMappings('Dev PC');
    expect(find.text('Development server'), findsOneWidget);
    expect(find.text('Development server（副本）'), findsNothing);
    await closeMappings();

    tester.view.physicalSize = const Size(620, 820);
    await tester.pumpAndSettle();
    await openMappings('Dev PC');
    expect(find.text('Development server'), findsOneWidget);
    await closeMappings();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
