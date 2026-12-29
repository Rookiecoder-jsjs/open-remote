// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/permissions.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'text_fonts.dart';

const _remoteChannel = MethodChannel('openremote_native/remote');

Future<void> _showWindowsRows(
  WidgetTester tester,
  Future<Object?> Function(MethodCall) handler,
  ValueChanged<bool> onReady, {
  bool settling = true,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
    if (call.method == 'hostPermissions') {
      return {'screen': true, 'input': true, 'fullDisk': true, 'screenPending': false};
    }
    return handler(call);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: const [Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ORTheme.build(brightness: Brightness.light),
    home: Scaffold(body: SingleChildScrollView(child: HostPermissionRows(guide: true, onReady: onReady))),
  ));
  if (settling) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump();
  }
}

Map<String, bool> _service({bool display = true}) =>
    {'supported': true, 'installed': true, 'running': true, 'virtualDisplay': display};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTextFonts);

  testWidgets(
    'HostPermissionGuide prompts once on missing Full Disk Access and banner opens fullDisk pane',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({});

      var fullDisk = false;
      final openedPanes = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
        switch (call.method) {
          case 'hostPermissions':
            return {
              'screen': true,
              'input': true,
              'fullDisk': fullDisk,
              'screenPending': false,
            };
          case 'openPermissionSettings':
            openedPanes.add(
              ((call.arguments as Map)['pane'] as String?) ?? '',
            );
            return null;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));
      const macApp = MethodChannel('openremote/macos_app');
      messenger.setMockMethodCallHandler(
        macApp,
        (_) async => {
          'closeAction': 'hide',
          'wakeMode': 'system',
          'loginStatus': 'disabled',
          'awdlHelper': 'ready',
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(macApp, null));

      late BuildContext rootContext;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.dark),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                rootContext = ctx;
                return const Column(
                  children: [
                    HostPermissionBanner(),
                    Expanded(child: HostPermissionRows()),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Banner and Settings › 安全 both surface Full Disk Access when missing.
      expect(find.textContaining('未开启被控权限'), findsOneWidget);
      expect(find.text('完全磁盘访问权限'), findsOneWidget);

      // First login triggers unified checklist modal once.
      final firstRun = HostPermissionGuide.onLogin(rootContext);
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsOneWidget);

      // Tapping "去授权" for Full Disk Access opens Privacy_AllFiles pane.
      await tester.tap(find.text('去授权').last);
      await tester.pump();
      expect(openedPanes, ['fullDisk']);

      // Dismissing with "稍后再说" persists the flag so second login stays quiet.
      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();
      await firstRun;

      await HostPermissionGuide.onLogin(rootContext);
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsNothing);

      // Banner remains available, opens checklist, and disappears once granted.
      await tester.tap(find.text('去开启'));
      await tester.pumpAndSettle();
      expect(find.text('开启被控权限'), findsOneWidget);

      fullDisk = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未开启被控权限'), findsNothing);
    },
  );

  testWidgets('Windows offers the service once and installs from the dialog', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    var installed = false, vdd = false, mic = false, approve = false;
    var pathChanged = false;
    String? failure;
    final installs = <bool>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_remoteChannel, (call) async {
      switch (call.method) {
        case 'hostPermissions':
          return {
            'screen': true,
            'input': true,
            'fullDisk': true,
            'screenPending': false,
          };
        case 'hostService':
          return {
            'supported': true,
            'installed': installed,
            'running': installed,
            'needsUpdate': pathChanged,
            'pathChanged': pathChanged,
            'virtualDisplay': vdd,
          };
        case 'checkVirtualDisplay':
          return vdd ? 0 : 18;
        case 'hostMicrophoneSetupIssue':
          return mic ? null : 'windows-virtual-device-missing';
        case 'installHostMicrophone':
          mic = true;
          return null;
        case 'installHostService':
          final display = (call.arguments as Map)['virtualDisplay'] == true;
          installs.add(display);
          if (failure != null) {
            throw PlatformException(code: failure, message: '5');
          }
          if (approve) display ? vdd = true : installed = true;
          return approve;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));

    late BuildContext rootContext;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ORTheme.build(brightness: Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              rootContext = ctx;
              return const HostPermissionBanner();
            },
          ),
        ),
      ),
    );
    // Setup installed the helper. Missing optional display support alone
    // must not prompt, or consume the one-time offer for a later issue.
    installed = mic = true;
    expect(await HostPermissionGuide.onLogin(rootContext), isFalse);
    expect(find.text('开启被控权限'), findsNothing);
    installed = mic = false;
    final first = HostPermissionGuide.onLogin(rootContext);
    await tester.pumpAndSettle();
    expect(find.text('开启被控权限'), findsOneWidget);
    expect(find.textContaining('无显示器也能远控'), findsOneWidget);
    expect(find.text('通过 VB-CABLE 接收主控端语音。'), findsOneWidget);
    expect(find.textContaining('未安装'), findsNothing);
    expect(find.text('安装'), findsNWidgets(3));
    // At the default text scale the three hints fit the 480 px setup dialog.
    // Larger accessibility fonts should still be free to wrap.
    for (final row in tester.widgetList<ORListRow>(find.byType(ORListRow))) {
      final hint = row.subtitle;
      if (hint == null) continue;
      final paragraph = tester.renderObject<RenderParagraph>(find.text(hint));
      final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: hint.length));
      expect(boxes.map((box) => box.top.round()).toSet(), hasLength(1), reason: hint);
      expect(paragraph.didExceedMaxLines, isFalse);
    }
    expect(find.textContaining('支持无显示器远控'), findsNothing);
    // Opening the dialog must not install anything by itself.
    expect(installs, isEmpty);

    // Declining the Windows prompt is reported and can be retried.
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(installs, [false]);
    expect(find.textContaining('已取消或失败'), findsOneWidget);
    approve = true;
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(find.text('已就绪'), findsOneWidget);
    expect(find.textContaining('系统助手'), findsOneWidget);
    expect(find.text('立即更新'), findsNothing);
    pathChanged = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('另一目录'), findsOneWidget);
    failure = 'cancelled';
    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已取消 Windows'), findsOneWidget);
    pathChanged = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('已取消 Windows'), findsNothing);
    for (final entry in {
      'vdd_conflict': 'MttVDD',
      'access_denied': '拒绝访问',
      'files_missing': '找不到安装文件',
      'helper_missing': '缺少 open-remote.exe',
      'timeout': '等待超时',
      'status_failed': '无法获取安装结果',
      'launch_failed': '无法启动安装程序',
      'install_failed': '安装程序返回错误。 (5)',
    }.entries) {
      failure = entry.key;
      await tester.tap(find.text('安装').first);
      await tester.pumpAndSettle();
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(installs.last, isTrue);
      expect(vdd, isFalse);
      if (failure == 'vdd_conflict') {
        // The install itself can detect a conflict after a clean preflight.
        expect(find.text('处理方法'), findsOneWidget);
        expect(find.text('安装'), findsOneWidget); // microphone only
        final count = installs.length;
        await tester.tap(find.byIcon(Icons.refresh_rounded).first);
        await tester.pumpAndSettle();
        expect(installs, hasLength(count));
        expect(find.text('处理方法'), findsNothing);
        expect(find.text('安装'), findsNWidgets(2));
      }
    }
    failure = null;
    await tester.tap(find.text('安装').first);
    await tester.pumpAndSettle();
    expect(installs.take(3), [false, false, false]);
    expect(vdd, isTrue);
    expect(find.text('驱动运行正常，支持无显示器远控。'), findsOneWidget);
    expect(find.textContaining('无显示器也能远控'), findsNothing);
    expect(find.textContaining('安装程序返回错误'), findsNothing);
    // The remote microphone is offered in the same dialog.
    expect(find.text('远程麦克风'), findsOneWidget);
    await tester.ensureVisible(find.text('安装'));
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(mic, isTrue);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await first;

    // Asked once, even if the service is removed later.
    installed = false;
    await HostPermissionGuide.onLogin(rootContext);
    await tester.pumpAndSettle();
    expect(find.text('开启被控权限'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('settings mention the Windows helper only when it needs attention', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    var installed = true, running = true, needsUpdate = false;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_remoteChannel, (call) async => switch (call.method) {
      'hostPermissions' => {'screen': true, 'input': true, 'fullDisk': true, 'screenPending': false},
      'checkVirtualDisplay' => 0,
      'hostService' => {
        'supported': true,
        'installed': installed,
        'running': running,
        'needsUpdate': needsUpdate,
        'virtualDisplay': true,
      },
      _ => null,
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_remoteChannel, null));
    Future<void> open({Locale locale = const Locale('zh')}) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ORTheme.build(brightness: Brightness.light),
        home: const Scaffold(body: SingleChildScrollView(child: HostPermissionRows())),
      ));
      await tester.pumpAndSettle();
    }

    final row = find.text('锁屏和系统弹窗');
    await open(locale: const Locale('en'));
    expect(find.text('Ready for control without a monitor.'), findsOneWidget);
    await open();
    expect(row, findsNothing);
    expect(find.text('虚拟显示器'), findsOneWidget);

    running = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(find.text('修复'), findsOneWidget);
    expect(find.textContaining('请先处理上方的系统助手'), findsOneWidget);
    expect(find.textContaining('支持无显示器远控'), findsNothing);
    running = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(find.text('已就绪'), findsNWidgets(3));
    expect(find.text('驱动运行正常，支持无显示器远控。'), findsOneWidget);

    for (final (state, label) in [(() => needsUpdate = true, '立即更新'), (() => installed = needsUpdate = false, '安装')]) {
      state();
      await open();
      expect(row, findsOneWidget);
      expect(find.text(label), findsWidgets);
    }
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Windows preflight catches a stale marker and preserves install failure until recheck', (tester) async {
    var check = 17;
    var probes = 0;
    var ready = false;
    await _showWindowsRows(tester, (call) async {
      switch (call.method) {
        case 'hostService':
          return _service();
        case 'checkVirtualDisplay':
          probes++;
          return check;
        case 'installHostService':
          check = 0; // a partial installation may still have an instance record
          throw PlatformException(code: 'install_failed', message: '1');
      }
      return null;
    }, (v) => ready = v);
    expect(find.text('驱动或配置不完整。'), findsOneWidget);
    expect(ready, isFalse);
    await tester.tap(find.text('修复'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(probes, 2);
    expect(find.textContaining('安装程序返回错误。 (1)'), findsOneWidget);
    expect(find.textContaining('支持无显示器远控'), findsNothing);
    expect(ready, isFalse);
    Future<void> scan() async {
      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pumpAndSettle();
    }
    await scan();
    expect(ready, isTrue);
    expect(find.text('已就绪'), findsNWidgets(2));
    for (final entry in {
      10: '已有其他 MttVDD 虚拟屏', 13: '找不到安装文件', 14: '请重启 Windows 后重新检测', 15: '仅支持 x64',
      16: '校验失败', 19: '无法检测', 20: '写入虚拟屏', 22: '待机状态',
      23: '虚拟屏正在使用', 1031: '问题代码 (31)', 0x20000057: '绑定虚拟屏驱动。 (87)',
    }.entries) {
      check = entry.key;
      await scan();
      expect(ready, isFalse);
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(find.textContaining('支持无显示器远控'), findsNothing);
      expect(find.textContaining(' · '), findsNothing);
      if (check == 10) {
        await tester.tap(find.text('处理方法'));
        await tester.pumpAndSettle();
        expect(find.textContaining('确认能在本机操作'), findsOneWidget);
        expect(find.textContaining('在原软件中移除 MttVDD 虚拟屏组件'), findsOneWidget);
        expect(find.textContaining('点击「重新检测」'), findsOneWidget);
        expect(find.text('卸载'), findsNothing);
        await tester.tap(find.text('好'));
        await tester.pumpAndSettle();
        expect(find.text('处理方法'), findsOneWidget);
        expect(ready, isFalse);
      } else {
        expect(find.text('处理方法'), findsNothing);
      }
      if (check == 10 || check == 14 || check == 15 || check == 16) {
        expect(find.text('修复'), findsNothing);
        expect(find.text('安装'), findsNothing);
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Windows mic recognises partial, disabled and conflicting endpoints without reinstalling', (tester) async {
    String? issue = 'mic-cable-disabled';
    var ready = false;
    var opened = 0;
    await _showWindowsRows(tester, (call) async {
      switch (call.method) {
        case 'hostService': return _service();
        case 'checkVirtualDisplay': return 0;
        case 'hostMicrophoneSetupIssue': return issue;
        case 'openSoundSettings': opened++; return true;
        case 'installHostMicrophone': fail('must not auto-install');
      }
      return null;
    }, (value) => ready = value);
    expect(ready, isFalse);
    expect(find.text('请启用 CABLE 输入和输出。'), findsOneWidget);
    await tester.tap(find.text('声音设置'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    for (final entry in <String?, String>{
      'windows-virtual-device-default-output': '请将播放和通信输出改为扬声器或耳机',
      'mic-cable-partial': '设备不完整',
      'mic-enumeration-failed': '无法读取音频设备',
      'windows-virtual-device-restart-required': '安装后请重启 Windows 再检测',
      null: '均已启用',
    }.entries) {
      issue = entry.key;
      await tester.tap(find.byIcon(Icons.refresh_rounded).last);
      await tester.pumpAndSettle();
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(find.text('安装'), findsNothing);
      expect(find.textContaining(' · '), findsNothing);
      expect(ready, issue == null);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Windows rejoins setup on reopening Settings without starting a second installer', (tester) async {
    var progress = 'install';
    var ready = false;
    await _showWindowsRows(tester, (call) async {
      switch (call.method) {
        case 'hostService': return _service();
        case 'checkVirtualDisplay': return 0;
        case 'hostMicrophoneProgress': return progress;
        case 'installHostMicrophone': fail('must not duplicate the installer');
      }
      return null;
    }, (value) => ready = value, settling: false);
    expect(ready, isFalse);
    expect(find.textContaining('确认安装'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
    progress = '';
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(ready, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Windows shows byte progress and retries a failed download using a local ZIP', (tester) async {
    const picker = MethodChannel('openremote_native');
    const zip = r'C:\用户\安装 包\VB-CABLE.zip';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (call) async => call.method == 'pickCablePackage' ? zip : null);
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    final download = Completer<void>();
    final installs = <String?>[];
    var progress = 'download 10240 20480';
    var ready = false;
    String? issue = 'windows-virtual-device-missing';
    await _showWindowsRows(tester, (call) async {
      switch (call.method) {
        case 'hostService': return _service();
        case 'checkVirtualDisplay': return 0;
        case 'hostMicrophoneSetupIssue': return issue;
        case 'hostMicrophoneProgress':
          return installs.isNotEmpty && !download.isCompleted ? progress : '';
        case 'installHostMicrophone':
          final path = (call.arguments as Map)['zip'] as String?;
          installs.add(path);
          if (path == null) {
            await download.future;
            throw PlatformException(code: 'mic-download-timeout');
          }
          issue = null;
      }
      return null;
    }, (value) => ready = value);
    await tester.tap(find.text('安装'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump();
    expect(find.textContaining('10 KiB · 50%'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
    progress = 'install';
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump();
    expect(find.textContaining('确认安装'), findsOneWidget);
    download.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('下载超时'), findsOneWidget);
    expect(ready, isFalse);
    await tester.tap(find.byIcon(Icons.folder_open_outlined));
    await tester.pumpAndSettle();
    expect(installs, [null, zip]);
    expect(ready, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}
