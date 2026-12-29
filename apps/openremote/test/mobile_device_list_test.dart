// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show OffsetLayer;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_app/ctl/ctl_service.dart';
import 'package:openremote_app/file_transfer/file_transfer_service.dart';
import 'package:openremote_app/file_transfer/mobile_files_page.dart';
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_app/session_window.dart' show remoteTargetFor;
import 'package:openremote_app/main.dart';
import 'package:openremote_app/mock.dart';
import 'package:openremote_app/pages/account_security.dart';
import 'package:openremote_app/pages/all_devices.dart';
import 'package:openremote_app/pages/device_detail.dart';
import 'package:openremote_app/pages/device_list.dart';
import 'package:openremote_app/pages/login.dart';
import 'package:openremote_app/pages/notifications.dart';
import 'package:openremote_app/pages/settings.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/session/session_preferences.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _phone = Size(390, 844);
const _landscapePhone = Size(844, 390);

class _DeviceClient extends OpenRemoteClient {
  _DeviceClient()
    : super(
        httpClient: MockClient((request) async {
          if (request.url.path != '/api/accounts/login') {
            return http.Response('{}', 404);
          }
          return http.Response(
            jsonEncode({
              'user': 'alice@example.com',
              'token': 'a' * 64,
              'expires': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
            }),
            200,
          );
        }),
      );

  FutureOr<List<RemoteDevice>> Function() deviceResponse = () => const [];

  @override
  Future<List<RemoteDevice>> devices() async => deviceResponse();

  @override
  Future<AccountInfo> account() async =>
      const AccountInfo(user: 'alice@example.com', devices: 1, deviceLimit: 8);
}

RemoteDevice _device(String name, {bool busy = false, bool lanBusy = false}) => RemoteDevice(
  id: 'b' * 32,
  name: name,
  platform: 'windows',
  online: true,
  busy: busy,
  lanBusy: lanBusy,
  accepts: true,
);

Future<void> _boot(WidgetTester tester, {OpenRemoteClient? client}) async {
  SharedPreferences.setMockInitialValues({});
  AppState.demoMode = client == null;
  addTearDown(() => AppState.demoMode = false);
  tester.view.physicalSize = _phone;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(OpenRemoteApp(client: client));
  await tester.pumpAndSettle();
}

Future<void> _gesture(
  WidgetTester tester,
  String method, [
  double progress = 0,
]) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/backgesture',
    const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, {
        'touchOffset': [tester.view.physicalSize.width * progress, 300.0],
        'progress': progress,
        'swipeEdge': 0,
      }),
    ),
    (_) {},
  );
  await tester.pump();
}

// Check every column, including the moving edge and the lower route's scrim.
// The first row below the inset is still above all toolbar controls.
Future<void> _checkStatusPaint(WidgetTester tester) async {
  final layer = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
  const inset = 32;
  final width = _phone.width.toInt();
  final rgba = await tester.runAsync(() async {
    final image = await layer.toImage(Rect.fromLTWH(0, 0, _phone.width, inset + 1));
    try {
      return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      image.dispose();
    }
  });
  final pixels = rgba!.buffer.asUint32List();
  final reference = pixels.sublist(inset * width);
  for (var y = 0; y < inset; y++) {
    expect(pixels.sublist(y * width, (y + 1) * width), reference, reason: 'status row $y');
  }
}

void main() {
  testWidgets('upgrading a signed-in build without an explicit address keeps the account', (tester) async {
    const server = 'https://saved.example.test';
    final oldSession = StoredSession(
      server: server,
      user: 'alice@example.com',
      token: 'a' * 64,
      expires: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
    );
    SharedPreferences.setMockInitialValues({
      'connection.session': jsonEncode(oldSession.toJson()),
    });
    AppState.demoMode = false;
    tester.view.physicalSize = _phone;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final revoked = <String>[];
    final client = OpenRemoteClient(
      httpClient: MockClient((request) async {
        if (request.method == 'DELETE' && request.url.path == '/api/account/session') {
          revoked.add(request.url.origin);
        }
        return http.Response('{}', 404);
      }),
    );
    await tester.pumpWidget(OpenRemoteApp(client: client));
    await tester.pumpAndSettle();
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    expect(state.loggedIn, isTrue);
    expect(state.server, server);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('connection.server'), server);
    final peer = LanPeer('b' * 32, 'Office', 'windows', 'd' * 64);
    state.lan.paired[peer.id] = peer;
    await tester.runAsync(() => state.setServer('https://new.example.test'));
    await tester.pump(const Duration(seconds: 3));
    expect(revoked, [server]);
    expect(state.loggedIn, isFalse);
    expect(state.server, 'https://new.example.test');
    expect(state.devices.single.id, peer.id);
    expect(prefs.getString('connection.session'), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('clearing the server preserves the local directory across restart', (tester) async {
    final client = _DeviceClient();
    await _boot(tester, client: client);
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    const server = 'https://relay.example.com';
    await state.setServer(server);
    final peer = LanPeer('b' * 32, 'Offline PC', 'windows', 'd' * 64);
    state.lan.paired[peer.id] = peer;
    state.lan.changed();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('lan.pairs.v1', [jsonEncode(peer.saved)]);
    await tester.runAsync(() => state.setServer('  '));
    await tester.pumpAndSettle();
    expect(state.server, isEmpty);
    expect(state.connected, isFalse);
    expect(client.server, isNull);
    expect(state.devices.single.id, peer.id);
    expect(find.text('Offline PC'), findsOneWidget);
    expect(find.text('远程协助'), findsNothing);
    expect(prefs.getString('connection.server'), '');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(OpenRemoteApp(client: _DeviceClient()));
    await tester.pumpAndSettle();
    final restarted = AppScope.of(tester.element(find.byType(ORTabBar)));
    expect(restarted.server, isEmpty);
    expect(restarted.connected, isFalse);
    expect(restarted.devices.single.id, peer.id);
    expect(find.text('Offline PC'), findsOneWidget);
    await restarted.setServer(server);
    expect(restarted.server, server);
    expect(restarted.connected, isTrue);
    // A mocked native host-name lookup has a two-second timeout.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('first launch needs neither a server nor a session', (tester) async {
    await _boot(tester, client: _DeviceClient());
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    expect(state.server, isEmpty);
    expect(find.text('随时连接你的设备'), findsOneWidget);
    expect(find.text('远程协助'), findsNothing);
    expect(find.text('登录'), findsOneWidget);
    expect(find.text('局域网配对'), findsOneWidget);
    state.lan.origin = 'http://127.0.0.1:4567';
    state.lan.changed();
    await tester.pumpAndSettle();
    for (final size in [const Size(320, 640), const Size(844, 390), const Size(1024,768)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size');
    }
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop occupancy never grants account takeover of a LAN session', (tester) async {
    final client = _DeviceClient();
    await _boot(tester, client: client);
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    final lan = state.lan;
    final peer = LanPeer('b' * 32, 'Office', 'windows', 'd' * 64)
      ..lastSeen = DateTime.now()
      ..address = '192.0.2.11:12345'
      ..trusted = true
      ..token = 'lan:${'0' * 60}'
      ..usage = 'account';
    lan.origin = 'http://127.0.0.1:4567';
    lan.paired[peer.id] = peer;
    lan.changed();
    await tester.pumpAndSettle();
    expect(state.devices.single.beingControlled, isTrue);
    expect(state.sessionUnavailable(state.devices.single), isTrue);
    await tester.tap(find.text('Office').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('正在通过账号连接'), findsOneWidget);
    expect(find.text('断开全部远控'), findsNothing);
    peer.usage = 'lan';
    lan.changed();
    await tester.pumpAndSettle();
    expect(state.sessionUnavailable(state.devices.single), isFalse);
    expect(find.text('连接后将断开当前局域网会话。'), findsOneWidget);
    expect(state.useLan(peer.id), isTrue);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('LAN and account directories coexist across sign-in and sign-out', (tester) async {
    final client = _DeviceClient();
    await _boot(tester, client: client);
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    final lan = state.lan;
    final a = LanPeer('b' * 32, 'Office', 'windows', 'd' * 64);
    final b = LanPeer('c' * 32, 'Studio', 'macos', 'e' * 64);
    expect(state.loggedIn, isFalse);
    expect(find.text('远程协助'), findsNothing);
    expect(find.byType(DeviceListPage), findsNothing);
    lan.seen[a.id] = a;
    lan.changed();
    await tester.pumpAndSettle();
    expect(find.text('附近的设备'), findsNothing);
    await tester.tap(find.text('局域网配对'));
    lan.changed();
    await tester.pumpAndSettle();
    expect(find.text('附近的设备'), findsOneWidget);
    expect(find.text('配对'), findsOneWidget);
    expect(state.devices, isEmpty);
    lan.origin = 'http://127.0.0.1:54321';
    for (final peer in [a,b]) {
      peer..token = 'lan:${peer.id}${'0' * 28}'..address = '192.0.2.10:12345'
          ..lastSeen = DateTime.now()..trusted = true;
      lan.paired[peer.id] = peer;
    }
    lan.changed();
    await tester.pumpAndSettle();
    expect(find.text('附近的设备'), findsNothing);
    expect(find.text('仅局域网'), findsNothing);
    expect(state.devices, hasLength(2));
    final local = remoteTargetFor(state, state.devices.first)!;
    expect(local.isLan, isTrue);
    expect(local.unlockOwner, isNull);
    expect(local.relayOnly, isFalse);
    final ctl = CtlService(state);
    final localRows = await ctl.run('devices', {}) as List;
    expect(localRows.first['paired'], isTrue);
    expect(localRows.first['preferLan'], isTrue);
    expect(localRows.first['accountDevice'], isFalse);
    expect(jsonEncode(localRows), isNot(contains(local.token)));
    expect((await state.quickLaunchApps(state.devices.first)).items, isEmpty);
    await state.saveQuickLaunchApps(state.devices.first, '', [const QuickLaunchApp('win:0000000000000001','Editor')]);
    client.deviceResponse = () => [_device('Account name')];
    await tester.runAsync(() async {
      await state.setServer('https://relay.example.com', save: false);
      await state.signIn('alice@example.com', 'secret1', register: false);
      await state.refreshDevices();
    });
    await tester.pumpAndSettle();
    expect(state.devices, hasLength(2));
    expect(state.devices.first.name, 'Account name');
    expect(find.text('仅局域网'), findsOneWidget);
    expect(find.text('远程协助'), findsOneWidget);
    final s = S.of(tester.element(find.byType(DeviceListPage)));
    expect(state.lanMark(s, a.id), '局域网');
    expect(state.lanMark(s, b.id), '仅局域网');
    final mixedRows = await ctl.run('devices', {}) as List;
    expect(mixedRows.first['paired'], isTrue);
    expect(mixedRows.first['accountDevice'], isTrue);
    expect(mixedRows.last['accountDevice'], isFalse);
    expect(remoteTargetFor(state,state.devices.first)!.token, a.token);
    client.deviceResponse = () => [_device('Account name', busy: true, lanBusy: true)];
    await state.refreshDevices();
    expect(state.localSession(state.devices.first), isTrue);
    expect(state.sessionUnavailable(state.devices.first), isFalse);
    expect(state.useLan(a.id), isTrue);
    await expectLater(state.takeOver(state.devices.first), throwsA(isA<ORClientFailure>()));
    a.trusted = false;
    expect(state.lanMark(s, a.id), isNull);
    expect(state.sessionUnavailable(state.devices.first), isTrue);
    expect(remoteTargetFor(state,state.devices.first)!.isLan, isFalse);
    a.trusted = true;
    client.deviceResponse = () => [_device('Account name', busy: true)];
    await state.refreshDevices();
    expect(state.accountSession(a.id), isTrue);
    expect(state.useLan(a.id), isFalse);
    client.deviceResponse = () => [_device('Account name')];
    await state.refreshDevices();
    client.deviceResponse = () => throw const ORClientFailure(ORClientFailure.network);
    await state.refreshDevices();
    await tester.pump(const Duration(seconds: 6));
    expect(state.deviceSyncFailure?.code, ORClientFailure.network);
    expect(state.loggedIn, isTrue);
    expect(state.devices, hasLength(2));
    expect(remoteTargetFor(state,state.devices.first)!.isLan, isTrue);
    expect(state.devices.first.controlPresence, ORPresence.online);
    expect((await state.quickLaunchApps(state.devices.first)).items.single.name, 'Editor');
    await tester.runAsync(state.signOut);
    await tester.pumpAndSettle();
    expect(find.text('远程协助'), findsNothing);
    expect(find.text('仅局域网'), findsNothing);
    expect(state.devices.first.name, 'Office');
    expect((await state.quickLaunchApps(state.devices.first)).items.single.name,'Editor');
    expect(remoteTargetFor(state,state.devices.first)!.token,local.token);
    final prefs = await SharedPreferences.getInstance();
    final pairs = prefs.getStringList('lan.pairs.v1')!;
    expect(pairs, hasLength(2));
    expect(pairs.join(), isNot(contains(local.token)));
    expect(pairs.join(), isNot(contains('alice@example.com')));
    state.forgetLan(a.id);
    expect(prefs.getStringList('lan.pairs.v1'), hasLength(1));
    await tester.pumpAndSettle();
    expect(state.devices.single.id,b.id);
    expect(find.text('局域网配对'), findsOneWidget);
    expect(find.text('输入被控端地址'), findsNothing);
    await tester.tap(find.text('局域网配对'));
    await tester.pumpAndSettle();
    expect(find.text('附近的设备'), findsOneWidget);
    expect(find.text('输入被控端地址'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('附近的设备'), findsNothing);
    expect(find.text('输入被控端地址'), findsNothing);
    expect(find.text('仅局域网'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });


  testWidgets('offline covers are muted only after expanding the offline group', (tester) async {
    await _boot(tester);
    Finder cards(ORPresence presence) => find.byWidgetPredicate(
      (w) => w is ORDeviceThumbCard && w.presence == presence,
    );
    expect(cards(ORPresence.offline), findsNothing);
    await tester.tap(find.textContaining('离线设备').first);
    final all = find.descendant(of: find.byType(ORHomeHeader), matching: find.byType(Container));
    expect(tester.getSize(all.last), const Size(88, 28));
    final cardsOnScreen = find.byType(ORDeviceThumbCard);
    final firstCard = tester.getRect(cardsOnScreen.first);
    expect(firstCard.left, 16);
    expect(firstCard.height, 72);
    expect(tester.getRect(cardsOnScreen.at(1)).top - firstCard.bottom, 10);
    await tester.pumpAndSettle();
    for (final presence in ORPresence.values) {
      final group = cards(presence);
      expect(group, findsWidgets);
      final filters = find.descendant(of: group, matching: find.byType(ColorFiltered));
      expect(filters, presence == ORPresence.offline ? findsOneWidget : findsNothing);
    }
  });

  testWidgets('phone tab titles share typography, spacing and status inset', (tester) async {
    tester.view.padding = const FakeViewPadding(top: 32, bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 32, bottom: 24);
    await _boot(tester);
    final header = find.byType(ORHomeHeader);
    final tabs = find.byType(ORTabBar);
    final first = tester.element(header).or;
    final style = first.text.display.copyWith(fontSize: first.metrics.pageTitleSize, fontWeight: FontWeight.w500, height: 28 / 22);
    for (final icon in [null, ORTabIcons.assist]) {
      if (icon != null) {
        await tester.tap(find.descendant(of: tabs, matching: find.byIcon(icon)));
        await tester.pumpAndSettle();
      }
      final widget = tester.widget<ORHomeHeader>(header);
      final title = find.descendant(of: header, matching: find.text(widget.title));
      expect(tester.widget<Text>(title).style, style);
      expect(tester.getRect(header).top, 0);
      expect(tester.getRect(header).height, 32 + ORHeaderSize.homeInset + ORHeaderSize.action);
      expect(tester.getCenter(title).dy, 32 + ORHeaderSize.homeInset + ORHeaderSize.action / 2);
      if (widget.action != null) {
        expect(tester.getSize(find.byWidget(widget.action!)).height, ORHeaderSize.action);
      }
    }
  });

  for (final brightness in Brightness.values) {
    testWidgets('status background travels with both Android routes in $brightness', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      tester.view.padding = const FakeViewPadding(top: 32, bottom: 24);
      tester.view.viewPadding = const FakeViewPadding(top: 32, bottom: 24);
      await _boot(tester);

      final home = find.byType(ORHomeHeader);
      final toolbar = find.byType(ORTopBar);
      final background = tester.element(home).or.colors.background;
      void checkHome(double x) {
        final paint = find.descendant(of: home, matching: find.byType(ColoredBox)).first;
        expect(tester.widget<ColoredBox>(paint).color, background);
        expect(tester.getRect(paint).top, 0);
        expect(tester.getRect(paint).left, closeTo(x, 0.01));
        expect(tester.getRect(paint).width, _phone.width);
      }
      void checkDetail(double x) {
        final bar = find.descendant(of: toolbar, matching: find.byType(AppBar));
        expect(tester.widget<AppBar>(bar).backgroundColor, background);
        final rect = tester.getRect(bar);
        expect(rect.top, 0);
        expect(rect.left, closeTo(x, 0.01));
        expect(rect.height, 32 + ORHeaderSize.toolbar);
        expect(rect.width, _phone.width);
        expect(SystemChrome.latestStyle?.statusBarIconBrightness,
            brightness == Brightness.light ? Brightness.dark : Brightness.light);
      }

      checkHome(0);
      await _checkStatusPaint(tester);
      await tester.tap(find.byType(ORDeviceThumbCard).first);
      await tester.pumpAndSettle();
      checkDetail(0);
      await _checkStatusPaint(tester);
      for (final cancel in [true, false]) {
        await _gesture(tester, 'startBackGesture');
        for (final progress in [0.25, 0.5, 0.75]) {
          await _gesture(tester, 'updateBackGestureProgress', progress);
          await tester.pump(const Duration(milliseconds: 320));
          checkDetail(_phone.width * progress);
          checkHome(_phone.width * (progress - 1) / 3);
          await _checkStatusPaint(tester);
        }
        await _gesture(tester, cancel ? 'cancelBackGesture' : 'commitBackGesture');
        await tester.pumpAndSettle();
        if (cancel) checkDetail(0);
        await _checkStatusPaint(tester);
      }
      checkHome(0);
    });
  }

  testWidgets('Android back pops files, then detail, one gesture at a time', (
    tester,
  ) async {
    await _boot(tester);
    await tester.tap(find.byType(ORDeviceThumbCard).first);
    await tester.pumpAndSettle();
    final detail = find.byType(DeviceDetailPage);
    final context = tester.element(detail);
    final detailRoute = ModalRoute.of(context)!;
    final service = FileTransferService(
      const RemoteTarget(
        server: 'https://example.invalid',
        token: 'test',
        source: 'local',
        target: 'remote',
      ),
    )..state = 'connected';
    addTearDown(service.dispose);
    final files = MaterialPageRoute<void>(
      builder: (_) => MobileFilesPage(service: service, deviceName: 'Remote PC'),
    );
    Navigator.of(context).push(files);
    await tester.pumpAndSettle();
    expect(find.byType(MobileFilesPage), findsOneWidget);
    expect(find.byType(ORTabBar), findsNothing);

    // Search consumes the first back without popping either route.
    await tester.tap(find.byIcon(AppIcons.search).first);
    await tester.pumpAndSettle();
    expect(files.popDisposition, RoutePopDisposition.doNotPop);
    await _gesture(tester, 'startBackGesture');
    await _gesture(tester, 'updateBackGestureProgress', 0.5);
    expect(files.popGestureInProgress, isFalse);
    expect(detailRoute.popGestureInProgress, isFalse);
    await _gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(files.isCurrent, isTrue);
    expect(files.popDisposition, RoutePopDisposition.pop);

    await _gesture(tester, 'startBackGesture');
    await _gesture(tester, 'updateBackGestureProgress', 0.5);
    expect(files.popGestureInProgress, isTrue);
    expect(detailRoute.isCurrent, isFalse);
    expect(find.byType(ORTabBar), findsNothing);
    await _gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(find.byType(MobileFilesPage), findsNothing);
    expect(detail, findsOneWidget);
    expect(find.byType(ORTabBar), findsNothing);

    await _gesture(tester, 'startBackGesture');
    await _gesture(tester, 'updateBackGestureProgress', 0.5);
    expect(detailRoute.popGestureInProgress, isTrue);
    await _gesture(tester, 'commitBackGesture');
    await tester.pumpAndSettle();
    expect(detail, findsNothing);
    expect(find.byType(DeviceListPage), findsOneWidget);
    expect(find.byType(ORTabBar), findsOneWidget);
  });

  testWidgets('Android covers and reveals the whole home route including tabs', (
    tester,
  ) async {
    await _boot(tester);
    final tabs = find.byType(ORTabBar);
    final list = find.byType(DeviceListPage);
    final detail = find.byType(DeviceDetailPage);
    final original = tester.element(tabs);
    final position = tester.getRect(tabs);

    void checkTransition() {
      final x = tester.getTopLeft(detail).dx;
      final shift = (x - _phone.width) / 3;
      expect(tester.element(tabs), same(original));
      expect(tester.getTopLeft(list).dx, closeTo(shift, 0.01));
      expect(tester.getTopLeft(tabs).dx, closeTo(shift, 0.01));
      expect(tester.getRect(tabs).top, position.top);
      expect(tester.getRect(tabs).size, position.size);
      expect(tester.getBottomRight(detail).dy, _phone.height);

      // The same foreground decoration must dim both the list and the bar.
      final scrim = find.ancestor(
        of: tabs,
        matching: find.byWidgetPredicate(
          (w) => w is DecoratedBox && w.position == DecorationPosition.foreground,
        ),
      ).first;
      expect(find.descendant(of: scrim, matching: list), findsOneWidget);
      final paint = tester.widget<DecoratedBox>(scrim).decoration as BoxDecoration;
      expect(paint.color!.a, closeTo(0.48 * (1 - x / _phone.width), 0.001));
      expect(tester.getRect(scrim).bottom, position.bottom);
      for (final type in [Opacity, FadeTransition, SlideTransition,
                          AnimatedOpacity, AnimatedSlide, FractionalTranslation]) {
        expect(find.descendant(of: scrim, matching: find.ancestor(
          of: tabs, matching: find.byType(type),
        )), findsNothing);
      }
    }

    await tester.tap(find.byType(ORDeviceThumbCard).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(tester.getTopLeft(detail).dx, inExclusiveRange(0, _phone.width));
    checkTransition();
    await tester.pumpAndSettle();
    expect(tabs, findsNothing);

    Future<void> preview() async {
      await _gesture(tester, 'startBackGesture');
      await _gesture(tester, 'updateBackGestureProgress', 0.5);
      await tester.pump(const Duration(milliseconds: 16));
      final early = tester.getTopLeft(detail).dx;
      expect(early, inExclusiveRange(0, 195));
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getTopLeft(detail).dx, inExclusiveRange(early, 195));
      await tester.pump(const Duration(milliseconds: 288));
      expect(tester.getTopLeft(detail).dx, closeTo(195, 0.01));
      checkTransition();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.getTopLeft(detail).dx, closeTo(195, 0.01));
      checkTransition();
    }

    await _gesture(tester, 'startBackGesture');
    await _gesture(tester, 'updateBackGestureProgress', 0.03);
    await tester.pump(const Duration(milliseconds: 140));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await _gesture(tester, 'cancelBackGesture');
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getTopLeft(detail).dx, inExclusiveRange(3, 8));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(detail).dx, 0);

    await preview();
    await _gesture(tester, 'cancelBackGesture');
    await tester.pump(const Duration(milliseconds: 30));
    checkTransition();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(detail).dx, 0);
    expect(tabs, findsNothing);
    await preview();
    await _gesture(tester, 'commitBackGesture');
    expect(tester.getTopLeft(detail).dx, closeTo(195, 0.01));
    await tester.pump(const Duration(milliseconds: 30));
    expect(tester.getTopLeft(detail).dx, greaterThan(195));
    checkTransition();
    await tester.pumpAndSettle();
    expect(detail, findsNothing);
    expect(tester.element(tabs), same(original));
    expect(tester.getRect(tabs), position);

    await tester.tap(find.byType(ORDeviceThumbCard).first);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(ORTopBar), matching: find.byTooltip('返回')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    checkTransition();
    await tester.pumpAndSettle();
    expect(tester.element(tabs), same(original));
  });

  test('file presence does not enable desktop control', () {
    final files = MockDevice.fromRemote(RemoteDevice(
      id: 'b' * 32, name: 'Demo Mac', platform: 'macos',
      online: true, busy: false, accepts: false, filesOnline: true,
    ));
    expect(files.presence, ORPresence.online);
    expect(files.controlPresence, ORPresence.offline);
    expect(files.controllable, isFalse);
    expect(files.remote!.filesOnline, isTrue);
    expect(MockDevice.fromRemote(_device('PC')).controllable, isTrue);
  });

  testWidgets('first sign-in keeps the list and tab bar full-height', (
    tester,
  ) async {
    await _boot(tester);
    final tabBar = find.byType(ORTabBar);
    final initialBarBottom = tester.getRect(tabBar).bottom;
    final contentBottom = tester.getRect(tabBar).top;
    final state = AppScope.of(tester.element(tabBar));
    state.loggedIn = false;
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即登录'));
    await tester.pumpAndSettle();
    final login = find.byType(LoginForm);
    final fields = find.descendant(of: login, matching: find.byType(TextField));
    await tester.enterText(fields.at(0), 'alice@example.com');
    await tester.enterText(fields.at(1), 'secret1');
    tester.view.viewInsets = const FakeViewPadding(bottom: 318);
    await tester.pumpAndSettle();
    final submit = find.descendant(of: login, matching: find.text('登录'));
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();

    expect(state.loggedIn, isTrue);
    expect(find.byType(LoginPage), findsNothing);
    expect(tester.getRect(tabBar).bottom, initialBarBottom);
    final list = find.descendant(
      of: find.byType(DeviceListPage),
      matching: find.byType(ListView),
    );
    expect(tester.getRect(list).bottom, contentBottom);
    tester.view.resetViewInsets();
    await tester.pump();
    expect(tester.getRect(list).bottom, contentBottom);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('${platform.name} shows tabs only on the three home pages', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.viewPadding = const FakeViewPadding(bottom: 24);
      tester.view.padding = const FakeViewPadding(bottom: 24);
      await _boot(tester);
      final tabs = find.byType(ORTabBar);
      final original = tester.element(tabs);
      final initial = tester.getRect(tabs);
      if (platform == TargetPlatform.android) {
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(initial, const Rect.fromLTWH(0, 761, 390, 83));
        final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
        expect(nav.indicatorColor, Colors.transparent);
        expect(nav.labelTextStyle!.resolve({})!.fontSize, 10);
        for (final item in nav.destinations.cast<NavigationDestination>()) {
          expect((item.icon as Icon).size, 22);
          expect((item.selectedIcon as Icon).size, 22);
        }
      } else {
        expect(find.byType(NavigationBar), findsNothing);
      }
      void checkHome(int index) {
        expect(tester.element(tabs), same(original));
        expect(tester.getRect(tabs), initial);
        expect(tester.widget<ORTabBar>(tabs).index, index);
      }
      Future<void> tapTab(String name, int index) async {
        await tester.tap(find.descendant(of: tabs, matching: find.text(name)));
        await tester.pumpAndSettle();
        checkHome(index);
      }
      checkHome(0);
      await tester.tap(find.byType(ORDeviceThumbCard).first);
      await tester.pumpAndSettle();
      expect(find.byType(DeviceDetailPage), findsOneWidget);
      expect(tabs, findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      checkHome(0);
      await tapTab('远程协助', 1);
      await tapTab('我的', 2);
      expect(find.byType(ORHomeHeader), findsNothing);
      expect(find.byType(ORProfileHeader), findsOneWidget);
      // On a short screen reselecting the visible tab also returns to the top.
      tester.view.physicalSize = const Size(390, 460);
      await tester.pumpAndSettle();
      final accountList = find.byType(ListView).first;
      final firstY = tester.getTopLeft(find.text('消息中心')).dy;
      await tester.drag(accountList, const Offset(0, -80));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('消息中心')).dy, lessThan(firstY));
      await tester.tap(find.descendant(of: tabs, matching: find.text('我的')));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('消息中心')).dy, firstY);
      tester.view.physicalSize = _phone;
      await tester.pumpAndSettle();
      checkHome(2);
      for (final (name, page) in [
        ('设置', SettingsPage),
        ('消息中心', MessageCenterPage),
        ('我的账户', AccountSecurityPage),
      ]) {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
        expect(find.byType(page), findsOneWidget);
        expect(tabs, findsNothing);
        if (page == AccountSecurityPage) {
          expect(find.text('账户与安全'), findsOneWidget);
          expect(find.text('退出登录'), findsOneWidget);
          await tester.tap(find.text('修改密码'));
          await tester.pumpAndSettle();
          expect(find.byType(PasswordChangePage), findsOneWidget);
          expect(find.text('重置密码'), findsOneWidget);
          expect(find.text('返回登录'), findsNothing);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        }
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        checkHome(2);
      }
      await tapTab('我的设备', 0);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('mobile system bars follow the theme across routes and tabs', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.padding = const FakeViewPadding(top: 32);
    await _boot(tester);
    void checkBars(Brightness icons) {
      expect(SystemChrome.latestStyle?.statusBarColor, Colors.transparent);
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, icons);
    }
    void expectSelectedTabIcon(IconData icon) {
      final tabIcon = find.descendant(
        of: find.byType(ORTabBar),
        matching: find.byIcon(icon),
      );
      expect(tabIcon, findsOneWidget);
      final widget = tester.widget<Icon>(tabIcon);
      expect(widget.icon!.fontFamily, contains('CupertinoIcons'));
      expect(widget.fill, isNull);
      expect(widget.weight, isNull);
    }

    checkBars(Brightness.dark);
    expectSelectedTabIcon(ORTabIcons.devicesSelected);
    await tester.tap(find.byType(ORDeviceThumbCard).first);
    await tester.pumpAndSettle();
    checkBars(Brightness.dark);
    Navigator.of(tester.element(find.byType(DeviceDetailPage))).pop();
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(ORTabBar), matching: find.byIcon(ORTabIcons.assist)),
    );
    await tester.pumpAndSettle();
    expectSelectedTabIcon(ORTabIcons.assistSelected);
    await tester.tap(
      find.descendant(of: find.byType(ORTabBar), matching: find.byIcon(ORTabIcons.account)),
    );
    await tester.pumpAndSettle();
    expectSelectedTabIcon(ORTabIcons.accountSelected);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpAndSettle();
    checkBars(Brightness.light);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('device badge follows another controller joining and leaving', (tester) async {
    final client = _DeviceClient();
    await _boot(tester, client: client);
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    await tester.runAsync(() async {
      await state.setServer('https://relay.example.com', save: false);
      await state.signIn('alice@example.com', 'secret1', register: false);
    });
    for (final busy in [false, true, false]) {
      client.deviceResponse = () async => [_device('Windows', busy: busy)];
      await state.refreshDevices();
      await tester.pumpAndSettle();
      expect(find.byType(ORDeviceThumbCard), findsOneWidget);
      final badge = find.descendant(
        of: find.byType(ORDeviceThumbCard),
        matching: find.byType(ORRemoteScreenIcon),
      );
      expect(badge, busy ? findsOneWidget : findsNothing);
      expect(find.byTooltip('被控中'), busy ? findsOneWidget : findsNothing);
      if (busy) {
        await tester.longPress(badge);
        await tester.pumpAndSettle();
        expect(find.text('被控中'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
      }
    }
  });

  testWidgets('pull to refresh works on an empty list and ignores stale data', (
    tester,
  ) async {
    final client = _DeviceClient();
    await _boot(tester, client: client);
    final state = AppScope.of(tester.element(find.byType(ORTabBar)));
    await tester.runAsync(() async {
      await state.setServer('https://relay.example.com', save: false);
      await state.signIn('alice@example.com', 'secret1', register: false);
      await state.refreshDevices();
    });
    await tester.pumpAndSettle();
    expect(find.text('暂无可被控设备'), findsOneWidget);
    expect(find.descendant(of: find.byType(DeviceListPage), matching: find.byType(Divider)), findsNothing);
    expect(find.text('局域网配对'), findsOneWidget);
    expect(find.text('输入被控端地址'), findsNothing);
    await tester.tap(find.text('局域网配对'));
    await tester.pumpAndSettle();
    expect(find.text('输入被控端地址'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    final staleResponse = Completer<List<RemoteDevice>>();
    final refreshedResponse = Completer<List<RemoteDevice>>();
    var requests = 0;
    client.deviceResponse = () =>
        requests++ == 0 ? staleResponse.future : refreshedResponse.future;
    final stale = state.refreshDevices();
    await tester.pump();
    expect(requests, 1);

    await tester.drag(find.byType(ORPullToRefresh), const Offset(0, 320));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(requests, 2);
    expect(find.descendant(of: find.byType(ORPullToRefresh), matching: find.byType(ORLoading)), findsOneWidget);
    refreshedResponse.complete([_device('Refreshed Windows')]);
    await tester.pumpAndSettle();
    expect(find.text('Refreshed Windows'), findsOneWidget);

    staleResponse.complete([_device('Older Windows')]);
    await stale;
    await tester.pumpAndSettle();
    expect(find.text('Refreshed Windows'), findsOneWidget);
    expect(find.text('Older Windows'), findsNothing);
    client.deviceResponse = () async => throw const ORClientFailure(ORClientFailure.network);
    await state.refreshDevices();
    await tester.pump();
    expect(find.text('Refreshed Windows'), findsOneWidget);
    expect(find.text('刷新中'), findsOneWidget);
    expect(state.refreshingDirectory, isTrue);
    expect(state.deviceSyncFailure, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(state.deviceSyncFailure, isNull);
    client.deviceResponse = () async => [_device('Back online')];
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('Back online'), findsOneWidget);
    expect(find.text('Refreshed Windows'), findsNothing);
    expect(find.text('刷新中'), findsNothing);
    expect(state.refreshingDirectory, isFalse);
    client.deviceResponse = () async => throw const ORClientFailure(ORClientFailure.network);
    await state.refreshDevices();
    await tester.pump(const Duration(seconds: 5));
    expect(state.deviceSyncFailure?.code, ORClientFailure.network);
    expect(state.devices.single.name, 'Back online');
    expect(state.devices.single.controllable, isFalse);
    expect(state.refreshingDirectory, isFalse);
  });

  for (final (platform, display) in [
    (TargetPlatform.iOS, _landscapePhone),
    (TargetPlatform.iOS, const Size(900, 600)), // Tablet in a narrow window.
    (TargetPlatform.android, _landscapePhone),
  ]) {
    final phone = display == _landscapePhone;
    testWidgets('${platform.name} $display orientation at startup and exit', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messenger = tester.binding.defaultBinaryMessenger;
      const window = MethodChannel('openremote/session_window');
      final orientations = <Object?>[];
      messenger.setMockMethodCallHandler(window, (call) async {
        if (call.method == 'setSessionOrientation') {
          orientations.add(call.arguments);
        }
        return null;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          orientations.add(call.arguments);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(window, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      tester.view.display.size = display;
      addTearDown(tester.view.display.resetSize);
      await _boot(tester);
      if (platform == TargetPlatform.iOS) {
        expect(orientations, phone ? [['DeviceOrientation.portraitUp']] : isEmpty);
      }
      await tester.tap(find.text('WIN-OFFICE-PC').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('进入桌面'));
      await tester.pumpAndSettle();
      final dock = find.byType(ORSessionDock);
      final operations = find.descendant(of: dock, matching: find.text('操作'));
      await tester.tap(operations);
      await tester.pumpAndSettle();
      if (phone) {
        await tester.tap(find.widgetWithText(ORActionTile, '旋转屏幕'));
        tester.view.physicalSize = _landscapePhone;
        await tester.pumpAndSettle();
        expect(
          orientations.last,
          platform == TargetPlatform.android
              ? true
              : [
                  'DeviceOrientation.landscapeLeft',
                  'DeviceOrientation.landscapeRight',
                ],
        );
        await tester.tap(operations);
        await tester.pumpAndSettle();
      } else {
        expect(find.widgetWithText(ORActionTile, '旋转屏幕'), findsNothing);
        expect(orientations, isEmpty);
      }
      await tester.tap(find.widgetWithText(ORActionTile, '退出远控').hitTestable());
      await tester.pump();
      expect(
        orientations.last,
        platform == TargetPlatform.android
            ? null
            : phone ? ['DeviceOrientation.portraitUp'] : isEmpty,
      );
      expect(
        find.byType(PhoneSessionPage, skipOffstage: false),
        findsOneWidget,
      );

      final count = orientations.length;
      tester.view.physicalSize = _phone;
      await tester.pumpAndSettle();
      expect(orientations, hasLength(count));
      expect(find.byType(PhoneSessionPage), findsNothing);
      expect(find.byType(ORDeviceHeroCard), findsOneWidget);
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      '${platform.name} phone switches to portrait for file transfer and restores landscape on return',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        SharedPreferences.setMockInitialValues({});
        tester.view.display.size = _landscapePhone;
        tester.view.physicalSize = _landscapePhone;
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.display.resetSize();
          tester.view.reset();
        });

        final messenger = tester.binding.defaultBinaryMessenger;
        const window = MethodChannel('openremote/session_window');
        final orientations = <Object?>[];
        final statusBarHidden = <bool>[];
        final immersive = <bool>[];
        messenger.setMockMethodCallHandler(window, (call) async {
          switch (call.method) {
            case 'setSessionOrientation':
              orientations.add(call.arguments);
            case 'hideStatusBar':
              statusBarHidden.add(call.arguments == true);
            case 'immersive':
              immersive.add(call.arguments == true);
          }
          return null;
        });
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          switch (call.method) {
            case 'SystemChrome.setPreferredOrientations':
              orientations.add(call.arguments);
            case 'SystemChrome.setEnabledSystemUIOverlays':
              final overlays = (call.arguments as List<Object?>?) ?? const [];
              statusBarHidden.add(!overlays.contains('SystemUiOverlay.top'));
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(window, null);
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        });

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('zh'),
            theme: ORTheme.build(brightness: Brightness.dark),
            home: PhoneSessionPage(
              deviceName: 'Mac Mini',
              landscape: true,
              preferenceHost: const SessionPreferenceHost.device(
                'https://example.test',
                'mac-1',
              ),
              onFiles: (ctx, _) async {
                expect(ctx.mounted, isTrue);
                await Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('MockFilesPage')),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        final expectedLandscape = platform == TargetPlatform.android
            ? true
            : [
                'DeviceOrientation.landscapeLeft',
                'DeviceOrientation.landscapeRight',
              ];
        final expectedPortrait = platform == TargetPlatform.android
            ? false
            : ['DeviceOrientation.portraitUp'];

        expect(orientations.last, expectedLandscape);
        expect(statusBarHidden.last, isTrue);
        if (platform == TargetPlatform.android) {
          expect(immersive.last, isTrue);
        }

        final s = S.of(tester.element(find.byType(PhoneSessionPage)));
        final dock = find.byType(ORSessionDock);
        await tester.tap(
          find.descendant(of: dock, matching: find.text(s.operations)),
        );
        await tester.pumpAndSettle();
        final panel = find.byKey(const ValueKey('session-panel-controls'));
        final more = find.descendant(of: panel, matching: find.text(s.more));
        await tester.scrollUntilVisible(
          more,
          80,
          scrollable: find
              .descendant(
                of: panel,
                matching: find.byWidgetPredicate(
                  (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
                ),
              )
              .first,
        );
        await tester.pumpAndSettle();
        await tester.tap(more);
        await tester.pumpAndSettle();
        await tester.tap(find.text(s.fileTransfer));
        await tester.pumpAndSettle();

        expect(find.text('MockFilesPage'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('session-panel-more')).hitTestable(),
          findsNothing,
        );
        expect(orientations.last, expectedPortrait);
        expect(statusBarHidden.last, isFalse);
        if (platform == TargetPlatform.android) {
          expect(immersive.last, isFalse);
        }

        Navigator.of(tester.element(find.text('MockFilesPage'))).pop();
        await tester.pumpAndSettle();

        expect(find.text('MockFilesPage'), findsNothing);
        expect(
          find.byKey(const ValueKey('session-panel-more')).hitTestable(),
          findsNothing,
        );
        expect(orientations.last, expectedLandscape);
        expect(statusBarHidden.last, isTrue);
        if (platform == TargetPlatform.android) {
          expect(immersive.last, isTrue);
        }
      },
    );
  }

  testWidgets('portrait phone closes bottom sheet before pushing file transfer', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    tester.view.display.size = _phone;
    tester.view.physicalSize = _phone;
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.display.resetSize();
      tester.view.reset();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: PhoneSessionPage(
          deviceName: 'Mac Mini',
          landscape: false,
          preferenceHost: const SessionPreferenceHost.device(
            'https://example.test',
            'mac-1',
          ),
          onFiles: (ctx, _) async {
            expect(ctx.mounted, isTrue);
            await Navigator.of(ctx).push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(
                  body: Center(child: Text('PortraitFilesPage')),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final s = S.of(tester.element(find.byType(PhoneSessionPage)));
    final dock = find.byType(ORSessionDock);
    await tester.tap(
      find.descendant(of: dock, matching: find.text(s.operations)),
    );
    await tester.pumpAndSettle();
    final panel = find.byKey(const ValueKey('session-panel-controls'));
    final more = find.descendant(of: panel, matching: find.text(s.more));
    await tester.scrollUntilVisible(
      more,
      80,
      scrollable: find
          .descendant(
            of: panel,
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            ),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.fileTransfer));
    await tester.pumpAndSettle();

    expect(find.text('PortraitFilesPage'), findsOneWidget);
    Navigator.of(tester.element(find.text('PortraitFilesPage'))).pop();
    await tester.pumpAndSettle();

    expect(find.text('PortraitFilesPage'), findsNothing);
    expect(find.byKey(const ValueKey('session-panel-more')), findsNothing);
  });

  testWidgets('tablet does not force portrait orientation for file transfer', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    const tablet = Size(900, 600);
    tester.view.display.size = tablet;
    tester.view.physicalSize = tablet;
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.display.resetSize();
      tester.view.reset();
    });

    final messenger = tester.binding.defaultBinaryMessenger;
    final orientations = <Object?>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') {
        orientations.add(call.arguments);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.dark),
        home: PhoneSessionPage(
          deviceName: 'Mac Mini',
          landscape: true,
          preferenceHost: const SessionPreferenceHost.device(
            'https://example.test',
            'mac-1',
          ),
          onFiles: (ctx, _) async {
            await Navigator.of(ctx).push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(
                  body: Center(child: Text('TabletFilesPage')),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final s = S.of(tester.element(find.byType(PhoneSessionPage)));
    final dock = find.byType(ORSessionDock);
    await tester.tap(
      find.descendant(of: dock, matching: find.text(s.operations)),
    );
    await tester.pumpAndSettle();
    final more = find.descendant(
      of: find.byKey(const ValueKey('session-panel-controls')),
      matching: find.text(s.more),
    );
    await tester.ensureVisible(more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.fileTransfer));
    await tester.pumpAndSettle();

    expect(find.text('TabletFilesPage'), findsOneWidget);
    expect(orientations, isEmpty);
  });

  testWidgets(
    'mobile session pauses video and audio during file transfer and background, but not PiP',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({});
      tester.view.display.size = _landscapePhone;
      tester.view.physicalSize = _landscapePhone;
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.display.resetSize();
        tester.view.reset();
      });

      final messenger = tester.binding.defaultBinaryMessenger;
      const remoteChannel = MethodChannel('openremote_native/remote');
      const windowChannel = MethodChannel('openremote/session_window');
      final mediaPauses = <bool>[];
      final mutes = <bool>[];
      messenger.setMockMethodCallHandler(remoteChannel, (call) async {
        switch (call.method) {
          case 'viewerStart':
            return {'id': 'pause-v1', 'textureId': 7, 'nativeVideo': false};
          case 'viewerQuality':
            final cmd = (call.arguments as Map)['command'] as Map;
            if (cmd['kind'] == 'media-pause') {
              mediaPauses.add(cmd['paused'] == true);
            }
          case 'viewerMute':
            mutes.add((call.arguments as Map)['muted'] == true);
          case 'viewerStop':
            return null;
        }
        return null;
      });
      messenger.setMockMethodCallHandler(windowChannel, (call) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(remoteChannel, null);
        messenger.setMockMethodCallHandler(windowChannel, null);
      });

      Future<void> emitViewer(Map<String, Object?> event) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('viewerEvent', {'id': 'pause-v1', 'event': event}),
        );
        await messenger.handlePlatformMessage(
          remoteChannel.name,
          data,
          (_) {},
        );
      }

      Future<void> emitPiP(bool inPip) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('pictureInPictureChanged', inPip),
        );
        await messenger.handlePlatformMessage(
          windowChannel.name,
          data,
          (_) {},
        );
      }

      final filesCompleter = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: PhoneSessionPage(
            deviceName: 'Mac Mini',
            landscape: true,
            remote: const RemoteTarget(
              server: 'https://example.test',
              token: 'tok',
              source: 'phone',
              target: 'mac-1',
              mode: 'control',
              platform: 'macos',
            ),
            onFiles: (ctx, _) => filesCompleter.future,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await emitViewer({'kind': 'accepted', 'mode': 'control'});
      await emitViewer({'kind': 'video-size', 'width': 1920, 'height': 1080});
      await tester.pumpAndSettle();

      expect(mediaPauses, isEmpty);
      expect(mutes.last, isFalse);

      // Open file transfer -> pauses media + mutes audio.
      final s = S.of(tester.element(find.byType(PhoneSessionPage)));
      final dock = find.byType(ORSessionDock);
      await tester.tap(
        find.descendant(of: dock, matching: find.text(s.operations)),
      );
      await tester.pumpAndSettle();
      final panel = find.byKey(const ValueKey('session-panel-controls'));
      final more = find.descendant(of: panel, matching: find.text(s.more));
      await tester.scrollUntilVisible(
        more,
        80,
        scrollable: find
            .descendant(
              of: panel,
              matching: find.byWidgetPredicate(
                (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
              ),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text(s.fileTransfer));
      await tester.pump();

      expect(mediaPauses, [true]);
      expect(mutes.last, isTrue);

      // The host may lose system sound while the file page covers the session.
      await emitViewer({'kind': 'system-audio-unavailable'});
      await tester.pumpAndSettle();
      expect(find.text(s.remoteSoundRetrying), findsNothing);

      // Return from file transfer -> resumes media + unmutes audio.
      filesCompleter.complete();
      await tester.pumpAndSettle();
      expect(mediaPauses, [true, false]);
      expect(mutes.last, isFalse);
      expect(find.text(s.remoteSoundRetrying), findsOneWidget);
      await emitViewer({'kind': 'system-audio-restored'});
      await tester.pumpAndSettle();
      expect(find.text(s.remoteSoundRestored), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();

      // Transient inactive (e.g. Control Center / Share Sheet) does not pause.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(mediaPauses, [true, false]);
      expect(mutes.last, isFalse);

      // OS background (hidden -> paused) pauses media + mutes audio.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(mediaPauses, [true, false, true]);
      expect(mutes.last, isTrue);

      // Entering PiP while backgrounded -> resumes media + unmutes audio.
      await emitPiP(true);
      await tester.pump();
      expect(mediaPauses, [true, false, true, false]);
      expect(mutes.last, isFalse);

      // Leaving PiP while still backgrounded -> pauses media + mutes audio again.
      await emitPiP(false);
      await tester.pump();
      expect(mediaPauses, [true, false, true, false, true]);
      expect(mutes.last, isTrue);

      // Returning to foreground (hidden -> inactive -> resumed) resumes media + audio.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(mediaPauses, [true, false, true, false, true, false]);
      expect(mutes.last, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('phone AllDevicesPage and DeviceDetailPage place ORTopBar in Scaffold.appBar', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await _boot(tester);

    await tester.tap(find.text('全部设备'));
    await tester.pumpAndSettle();
    final allScaffold = tester.widget<Scaffold>(
      find.descendant(
        of: find.byType(AllDevicesPage),
        matching: find.byType(Scaffold),
      ),
    );
    expect(allScaffold.appBar, isA<ORTopBar>());

    Navigator.of(tester.element(find.byType(AllDevicesPage))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byType(ORDeviceThumbCard).first);
    await tester.pumpAndSettle();
    final detailScaffold = tester.widget<Scaffold>(
      find.descendant(
        of: find.byType(DeviceDetailPage),
        matching: find.byType(Scaffold),
      ),
    );
    expect(detailScaffold.appBar, isA<ORTopBar>());
    final detailBar = detailScaffold.appBar! as ORTopBar;
    expect(detailBar.actions, hasLength(1));
  });

  for (final glass in [false, true]) {
    testWidgets(
      'DeviceDetailPage top bar right action aligns with pagePadding (${glass ? "iOS glass" : "Android"})',
      (tester) async {
        debugDefaultTargetPlatformOverride =
            glass ? TargetPlatform.iOS : TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        SharedPreferences.setMockInitialValues({});
        AppState.demoMode = true;
        addTearDown(() => AppState.demoMode = false);
        tester.view.physicalSize = _phone;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        if (glass) {
          final messenger = tester.binding.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
            call,
          ) async => null);
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform_views,
              null,
            ),
          );
        }

        await tester.pumpWidget(
          glass
              ? const ORGlassBarScope(child: OpenRemoteApp())
              : const OpenRemoteApp(),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(ORDeviceThumbCard).first);
        await tester.pumpAndSettle();

        final heroRect = tester.getRect(find.byType(ORDeviceHeroCard));
        expect(heroRect.left, closeTo(ORSpace.lg, 0.01));
        expect(_phone.width - heroRect.right, closeTo(ORSpace.lg, 0.01));

        final topBar = find.descendant(
          of: find.byType(DeviceDetailPage),
          matching: find.byType(ORTopBar),
        );
        if (glass) {
          final views = find.descendant(
            of: topBar,
            matching: find.byType(UiKitView),
          );
          expect(views, findsNWidgets(2));
          final backRect = tester.getRect(views.first);
          final moreRect = tester.getRect(views.last);
          expect(backRect.left, closeTo(heroRect.left, 0.01));
          expect(_phone.width - moreRect.right, closeTo(ORSpace.lg, 0.01));
          expect(_phone.width - moreRect.right, closeTo(backRect.left, 0.01));
        } else {
          final moreButton = find.descendant(
            of: topBar,
            matching: find.byType(ORIconButton),
          );
          expect(moreButton, findsOneWidget);
          expect(
            _phone.width - tester.getRect(moreButton).right,
            closeTo(ORSpace.lg, 0.01),
          );
          expect(
            tester.getRect(moreButton).right,
            closeTo(heroRect.right, 0.01),
          );
        }
      },
    );
  }
}
