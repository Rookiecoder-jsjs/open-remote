// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_app/main.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LinuxTestClient extends OpenRemoteClient {
  _LinuxTestClient(this.deviceList)
      : super(
          httpClient: MockClient((request) async {
            if (request.url.path == '/api/accounts/login') {
              return http.Response(
                jsonEncode({
                  'user': 'linux@example.com',
                  'token': 'a' * 64,
                  'expires':
                      DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
                }),
                200,
              );
            }
            return http.Response('{}', 404);
          }),
        );

  final List<RemoteDevice> deviceList;

  @override
  Future<List<RemoteDevice>> devices() async => deviceList;

  @override
  Future<AccountInfo> account() async => const AccountInfo(
    user: 'linux@example.com',
    devices: 2,
    deviceLimit: 8,
  );
}

RemoteDevice _linuxRemoteDevice({
  String id = '11111111111111111111111111111111',
  String name = 'Ubuntu X11 Host',
}) => RemoteDevice(
  id: id,
  name: name,
  platform: 'linux',
  online: true,
  busy: false,
  accepts: true,
  filesOnline: true,
  tools: true,
  details: const DeviceDetails(osVersion: 'Ubuntu 24.04.1 LTS'),
);

void main() {
  testWidgets('LAN pairing includes nearby account hosts until paired', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    AppState.demoMode = false;
    tester.view.physicalSize = const Size(1260, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final host = _linuxRemoteDevice(name: 'Office PC');
    final client = _LinuxTestClient([host]);
    await tester.pumpWidget(OpenRemoteApp(client: client));
    await tester.pumpAndSettle();
    final state = AppScope.of(tester.element(find.byType(ORSidebar)));
    await tester.runAsync(() async {
      await state.setServer('http://127.0.0.1:8080', save: false);
      await state.signIn('linux@example.com', 'password123', register: false);
    });
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    final lan = state.lan;
    lan.origin = 'test';
    lan.failed = false;
    lan.discoverFailed = false;
    await tester.tap(find.text('局域网配对'));
    await tester.pumpAndSettle();
    expect(find.text('暂未发现新设备'), findsOneWidget);

    final peer = LanPeer(host.id, 'pc.local', host.platform, 'a' * 64)
      ..address = '192.168.0.2:1234';
    lan.seen[host.id] = peer;
    lan.changed();
    await tester.pumpAndSettle();
    expect(state.nearby, hasLength(1));
    final count = find.descendant(
      of: find.byType(ORSidebar),
      matching: find.text('1'),
    );
    expect(count, findsOneWidget);
    expect(find.text('暂未发现新设备'), findsNothing);
    expect(find.text('同一账号 · 未配对'), findsOneWidget);
    final row = tester.widget<ORDeviceRow>(find.byType(ORDeviceRow));
    expect(row.name, host.name);
    expect(state.useLan(host.id), isFalse);
    await tester.tap(find.text('配对'));
    await tester.pumpAndSettle();
    expect(lan.pairing, host.id);
    expect(lan.paired, isEmpty);
    expect(find.text('配对中'), findsOneWidget);

    lan.pairing = null;
    lan.paired[host.id] = peer;
    lan.changed();
    await tester.pumpAndSettle();
    expect(state.nearby, isEmpty);
    expect(count, findsNothing);
    expect(find.text('同一账号 · 未配对'), findsNothing);
    expect(find.text('暂未发现新设备'), findsOneWidget);
    expect(state.devices.where((d) => d.id == host.id), hasLength(1));

    lan.paired.clear();
    lan.seen[host.id] = LanPeer(host.id, 'Mismatch', 'macos', 'e' * 64);
    final other = LanPeer('2' * 32, 'Laptop', 'macos', 'b' * 64)
      ..address = '192.168.0.3:1234';
    final self = client.device!.id;
    lan.seen[other.id] = other;
    lan.seen[self] = LanPeer(self, 'Self', 'linux', 'c' * 64);
    lan.seen['phone'] = LanPeer('phone', 'Phone', 'ios', 'd' * 64);
    lan.changed();
    await tester.pumpAndSettle();
    expect(state.nearby.single.peer, same(other));
    expect(find.text('Laptop'), findsOneWidget);
    expect(find.text('同一账号 · 未配对'), findsNothing);
  }, variant: TargetPlatformVariant({TargetPlatform.linux}));
}
