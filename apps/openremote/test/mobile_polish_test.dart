// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/file_transfer/file_transfer_page.dart';
import 'package:openremote_app/file_transfer/file_transfer_service.dart';
import 'package:openremote_app/file_transfer/mobile_downloads.dart';
import 'package:openremote_app/file_transfer/mobile_files_page.dart';
import 'package:openremote_app/main.dart';
import 'package:openremote_app/mock.dart';
import 'package:openremote_app/pages/device_info.dart';
import 'package:openremote_app/pages/device_tools.dart';
import 'package:openremote_app/pages/me.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/terminal_sessions.dart';
import 'package:openremote_app/pages/terminal_workspace.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestFilesService extends FileTransferService {
  _TestFilesService({String initialState = 'connecting', bool remoteBusy = false})
    : super(
        const RemoteTarget(
          server: 'https://example.invalid',
          token: 'test',
          source: 'phone',
          target: 'host',
        ),
      ) {
    state = initialState;
    remote
      ..path = '/Work'
      ..writable = true
      ..busy = remoteBusy
      ..entries = const [];
  }

  @override
  Future<void> connect() async {}

  void setTasks(List<Map<String, dynamic>> value) {
    tasks = value;
    notifyListeners();
  }
}

Widget _zhApp({required ThemeData theme, required Widget home}) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: theme,
  home: home,
);

void main() {
  group('Item 1: more tools spacing matches device info', () {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('${platform.name} more tools gap equals device info gap', (
        tester,
      ) async {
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
        final toolsBar = tester.getRect(find.byType(AppBar).last);
        final firstTool = tester.getRect(
          find.byKey(const ValueKey(DeviceTool.files)),
        );
        final toolsGap = firstTool.top - toolsBar.bottom;

        // Compare against DeviceInfoPage on the same device & padding.
        final appearance = ORAppearance();
        final state = AppState(appearance: appearance);
        addTearDown(state.dispose);
        addTearDown(appearance.dispose);
        await tester.pumpWidget(
          AppScope(
            state: state,
            child: MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
              theme: ORTheme.build(brightness: Brightness.light),
              home: DeviceInfoPage(device: mockDevices.first),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final infoBar = tester.getRect(find.byType(AppBar).last);
        final firstGroup = tester.getRect(find.byType(ORListGroup).first);
        final infoGap = firstGroup.top - infoBar.bottom;

        expect(toolsGap, closeTo(ORSpace.md, 0.5));
        expect(toolsGap, closeTo(infoGap, 0.5));
      });
    }
  });

  group('Item 2: unified ORLoadingState with text across pages', () {
    testWidgets('MobileFilesPage uses ORLoadingState while connecting and reading files', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final service = _TestFilesService(initialState: 'connecting');
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _zhApp(
          theme: ORTheme.build(brightness: Brightness.light),
          home: MobileFilesPage(service: service, deviceName: 'Mac'),
        ),
      );

      expect(find.byType(ORLoadingState), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('正在连接文件传输…'), findsOneWidget);

      service.state = 'connected';
      service.remote.busy = true;
      service.notifyListeners();
      await tester.pump();
      expect(find.byType(ORLoadingState), findsOneWidget);
      expect(find.text('正在读取文件…'), findsOneWidget);
    });

    testWidgets('FileTransferPage desktop pane uses ORLoadingState without CircularProgressIndicator', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final service = _TestFilesService(initialState: 'negotiating');
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _zhApp(
          theme: ORTheme.build(brightness: Brightness.light),
          home: FileTransferPage(service: service, deviceName: 'Mac'),
        ),
      );

      expect(find.byType(ORLoadingState), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('正在建立文件连接…'), findsOneWidget);
    });

    testWidgets('TerminalWorkspace shows ORLoadingState with connecting text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final sessions = TerminalSessions(
        send: (_) {},
        render: (_) {},
        retry: () {},
      )..connecting();
      addTearDown(sessions.dispose);

      await tester.pumpWidget(
        MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          home: TerminalWorkspace(
            sessions: sessions,
            screen: const SizedBox.shrink(),
            deviceName: 'Mac',
            paste: () {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1600));

      expect(find.byType(ORLoadingState), findsOneWidget);
      expect(find.text('正在连接终端…'), findsOneWidget);
    });
  });

  group('Item 3: view-only to control mode switch', () {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('${platform.name} upgrades view session to control seamlessly with host-busy retry', (
        tester,
      ) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 760);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const remote = MethodChannel('openremote_native/remote');
        final messenger = tester.binding.defaultBinaryMessenger;
        final starts = <Map<Object?, Object?>>[];
        final stopped = <String>[];
        final inputs = <Map<Object?, Object?>>[];
        var screenshotCalls = 0;

        messenger.setMockMethodCallHandler(remote, (call) async {
          final args = call.arguments as Map<Object?, Object?>?;
          switch (call.method) {
            case 'viewerStart':
              starts.add(Map<Object?, Object?>.from(args!));
              return {'id': 'v-${starts.length}', 'textureId': starts.length};
            case 'viewerStop':
              stopped.add('${args!['id']}${args['keepPicture'] == true ? ' kept' : ''}');
              return null;
            case 'viewerScreenshot':
              screenshotCalls++;
              return null;
            case 'viewerInput':
              inputs.add(Map<Object?, Object?>.from(args!));
              return null;
            default:
              return null;
          }
        });
        addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

        Future<void> sendEvent(int viewer, Map<String, Object?> value) async {
          await messenger.handlePlatformMessage(
            remote.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('viewerEvent', {'id': 'v-$viewer', 'event': value}),
            ),
            (_) {},
          );
          await tester.pump();
        }

        await tester.pumpWidget(
          _zhApp(
            theme: ORTheme.build(brightness: Brightness.dark),
            home: const PhoneSessionPage(
              deviceName: 'Demo Mac',
              viewOnly: true,
              remote: RemoteTarget(
                server: 'https://remote.example.com',
                token: 'tok',
                source: 'phone',
                target: 'demo-mac',
                mode: 'view',
                platform: 'macos',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(starts, hasLength(1));
        expect(starts.first['mode'], 'view');

        await sendEvent(1, {'kind': 'accepted', 'mode': 'view'});
        await sendEvent(1, {'kind': 'state', 'state': 'connected'});
        expect(find.text('已连接，正在准备远程画面…'), findsOneWidget);
        await sendEvent(1, {'kind': 'video-size', 'width': 1920, 'height': 1080});
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('已连接，正在准备远程画面…'), findsNothing);
        expect(find.text('仅观看中，触控不会发送到对方'), findsOneWidget);

        // Open operations sheet and tap 仅观看 to switch to control.
        await tester.tap(
          find.descendant(
            of: find.byType(ORSessionDock),
            matching: find.text('操作'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('仅观看').last);
        await tester.pump();
        await tester.pump();

        expect(screenshotCalls, 0);
        expect(stopped, ['v-1 kept']);
        final lastFrame = find.byWidgetPredicate((w) => w is Texture && w.textureId == 1);
        expect(lastFrame, findsOneWidget);
        expect(starts, hasLength(2));
        expect(starts.last['mode'], 'control');
        expect(find.text('正在切换到操控…'), findsOneWidget);
        expect(find.text('仅观看中，触控不会发送到对方'), findsNothing);

        // Simulate brief host-busy while old session winds down on signal server.
        await sendEvent(2, {
          'kind': 'error',
          'errorCode': 'account_host_busy',
          'error': '该设备当前有传入会话',
        });
        await sendEvent(2, {'kind': 'ended'});
        expect(find.text('正在切换到操控…'), findsOneWidget);
        expect(find.text('重新连接'), findsNothing);

        await tester.pump(const Duration(milliseconds: 250));
        expect(starts, hasLength(3));
        expect(starts.last['mode'], 'control');
        expect(lastFrame, findsOneWidget);
        expect(stopped, isNot(contains('v-1')));

        await sendEvent(3, {'kind': 'accepted', 'mode': 'control'});
        await sendEvent(3, {'kind': 'video-size', 'width': 1920, 'height': 1080});
        await tester.pump();
        expect(lastFrame, findsNothing);
        expect(stopped, contains('v-1'));

        expect(find.text('正在切换到操控…'), findsNothing);
        expect(find.text('仅观看中，触控不会发送到对方'), findsNothing);
        expect(find.byWidgetPredicate((w) => w is Texture && w.textureId == 3), findsOneWidget);

        // Tap the screen to verify input is now forwarded in control mode.
        await tester.tapAt(const Offset(195, 300));
        await tester.pump(const Duration(milliseconds: 100));
        expect(inputs, isNotEmpty);

        // Toggling view-only on and back off after control is granted stays local (no reconnect).
        await tester.tap(
          find.descendant(
            of: find.byType(ORSessionDock),
            matching: find.text('操作'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('仅观看').last);
        await tester.pump();
        expect(starts, hasLength(3));
        await tester.tap(find.text('仅观看').last);
        await tester.pump();
        expect(starts, hasLength(3));

        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('shows clear reason when host only grants view-only on upgrade', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const remote = MethodChannel('openremote_native/remote');
      final messenger = tester.binding.defaultBinaryMessenger;
      final starts = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(remote, (call) async {
        final args = call.arguments as Map<Object?, Object?>?;
        if (call.method == 'viewerStart') {
          starts.add(Map<Object?, Object?>.from(args!));
          return {'id': 'd-${starts.length}', 'textureId': starts.length};
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

      Future<void> sendEvent(int viewer, Map<String, Object?> value) async {
        await messenger.handlePlatformMessage(
          remote.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('viewerEvent', {'id': 'd-$viewer', 'event': value}),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tester.pumpWidget(
        _zhApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: const PhoneSessionPage(
            deviceName: 'Partner Mac',
            viewOnly: true,
            remote: RemoteTarget(
              server: 'https://remote.example.com',
              token: 'tok',
              source: 'phone',
              assistTarget: '123456789',
              mode: 'view',
              platform: 'macos',
            ),
          ),
        ),
      );
      await tester.pump();
      await sendEvent(1, {'kind': 'accepted', 'mode': 'view'});
      await sendEvent(1, {'kind': 'video-size', 'width': 1920, 'height': 1080});
      await tester.pump(const Duration(seconds: 1));

      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text('操作'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅观看').last);
      await tester.pump();
      await tester.pump();
      expect(starts, hasLength(2));
      expect(starts.last['mode'], 'control');

      // Remote host replies waiting, then grants view-only instead of control.
      await sendEvent(2, {'kind': 'state', 'state': 'waiting'});
      expect(find.text('等待 Partner Mac 同意操控…'), findsOneWidget);

      await sendEvent(2, {'kind': 'accepted', 'mode': 'view'});
      await sendEvent(2, {'kind': 'video-size', 'width': 1920, 'height': 1080});
      await tester.pump();

      expect(find.text('对方仅允许观看，未授权操控'), findsOneWidget);
      expect(find.text('仅观看中，触控不会发送到对方'), findsOneWidget);

      // Tapping again does not reconnect needlessly; explains the host restriction.
      await tester.pump(const Duration(seconds: 5));
      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text('操作'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅观看').last);
      await tester.pump();
      expect(starts, hasLength(2));
      expect(find.text('对方仅允许观看，未授权操控'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('shows denial reason when host rejects control request', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(390, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const remote = MethodChannel('openremote_native/remote');
      final messenger = tester.binding.defaultBinaryMessenger;
      final starts = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(remote, (call) async {
        final args = call.arguments as Map<Object?, Object?>?;
        if (call.method == 'viewerStart') {
          starts.add(Map<Object?, Object?>.from(args!));
          return {'id': 'r-${starts.length}', 'textureId': starts.length};
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(remote, null));

      Future<void> sendEvent(int viewer, Map<String, Object?> value) async {
        await messenger.handlePlatformMessage(
          remote.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('viewerEvent', {'id': 'r-$viewer', 'event': value}),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tester.pumpWidget(
        _zhApp(
          theme: ORTheme.build(brightness: Brightness.dark),
          home: const PhoneSessionPage(
            deviceName: 'Partner Mac',
            viewOnly: true,
            remote: RemoteTarget(
              server: 'https://remote.example.com',
              token: 'tok',
              source: 'phone',
              assistTarget: '123456789',
              mode: 'view',
              platform: 'macos',
            ),
          ),
        ),
      );
      await tester.pump();
      await sendEvent(1, {'kind': 'accepted', 'mode': 'view'});
      await sendEvent(1, {'kind': 'video-size', 'width': 1920, 'height': 1080});
      await tester.pump(const Duration(seconds: 1));

      await tester.tap(
        find.descendant(
          of: find.byType(ORSessionDock),
          matching: find.text('操作'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅观看').last);
      await tester.pump();
      await tester.pump();

      await sendEvent(2, {'kind': 'error', 'error': '被控端拒绝连接或确认超时'});
      await sendEvent(2, {'kind': 'ended'});
      await tester.pumpAndSettle();

      expect(find.text('对方拒绝了操控请求或确认超时'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('Item 4: downloaded files open system file manager directly', () {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('${platform.name} MePage opens system file manager directly without pushing a page', (
        tester,
      ) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const channel = MethodChannel('openremote/downloads');
        final calls = <MethodCall>[];
        var shouldFail = false;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (shouldFail) {
            throw PlatformException(code: 'files_unavailable');
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final appearance = ORAppearance();
        final state = AppState(appearance: appearance);
        addTearDown(state.dispose);
        addTearDown(appearance.dispose);
        await tester.pumpWidget(
          AppScope(
            state: state,
            child: _zhApp(
              theme: ORTheme.build(brightness: Brightness.light),
              home: Scaffold(body: MePage(openSettings: () {})),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('下载的文件'));
        await tester.pumpAndSettle();
        expect(calls, hasLength(1));
        expect(calls.single.method, 'openInFileManager');
        expect(find.byType(MePage), findsOneWidget);

        // When native fails to open both folder and fallback, show error toast.
        shouldFail = true;
        await tester.tap(find.text('下载的文件'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('无法打开系统文件管理器'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      });

      testWidgets('${platform.name} MobileTransferSheet Open passes file fallback to system file manager', (
        tester,
      ) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const channel = MethodChannel('openremote/downloads');
        final calls = <MethodCall>[];
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final downloads = MobileDownloads.instance;
        final previousRecords = downloads.records;
        downloads.records = [
          DownloadRecord(
            id: 'task-1-0',
            name: 'report.pdf',
            location: platform == TargetPlatform.android
                ? 'content://media/external/downloads/42'
                : '/sandbox/Documents/Transfers/report.pdf',
            device: 'Mac',
            time: 1765600000000,
            size: 4096,
            taskId: 'task-1',
          ),
        ];
        addTearDown(() => downloads.records = previousRecords);

        final service = _TestFilesService(initialState: 'connected');
        service.setTasks([
          {
            'id': 'task-1',
            'direction': 'download',
            'name': 'report.pdf',
            'state': 'completed',
            'totalBytes': 4096,
            'transferredBytes': 4096,
          },
        ]);
        addTearDown(service.dispose);

        await tester.pumpWidget(
          _zhApp(
            theme: ORTheme.build(brightness: Brightness.light),
            home: Scaffold(
              body: MobileTransferSheet(service: service, downloads: downloads),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开'));
        await tester.pumpAndSettle();
        expect(calls, hasLength(1));
        expect(calls.single.method, 'openInFileManager');
        expect(calls.single.arguments, {
          'location': downloads.records.single.location,
          'name': 'report.pdf',
        });
      });
    }
  });
}
