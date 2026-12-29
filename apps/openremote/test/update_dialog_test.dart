// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:pub_semver/pub_semver.dart';

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/dialogs.dart';
import 'package:openremote_app/device_update_ui.dart';
import 'package:openremote_app/release_installer.dart';
import 'package:openremote_app/release_updates.dart';
import 'package:openremote_app/state.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'unsigned_feed.dart';

class _PhoneUpdates extends ReleaseUpdates {
  _PhoneUpdates()
    : super(
        platform: TargetPlatform.android,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: '0.1.4',
          buildNumber: '89',
        ),
      );

  int checks = 0;
  bool installed = false;

  @override
  Future<void> check() async {
    checks++;
    status = UpdateStatus.checking;
    await readInstalledBuild();
    status = checks == 1 ? UpdateStatus.unavailable : UpdateStatus.available;
    release = AppRelease(
      Version.parse('0.1.5'),
      'v0.1.5',
      'Phone improvements',
    );
    notifyListeners();
  }

  @override
  Future<void> download() async {
    transfer = UpdateTransfer.downloading;
    downloadPercent = 42;
    notifyListeners();
  }

  @override
  bool get canInstall => transfer == UpdateTransfer.confirmation;

  void ready() {
    transfer = UpdateTransfer.confirmation;
    notifyListeners();
  }

  @override
  Future<void> install(Future<void> Function() prepareToQuit) async =>
      installed = true;
}

void main() {
  testWidgets('minimum blocks the main window until policy is lifted', (
    tester,
  ) async {
    final appearance = ORAppearance();
    final updates = _PhoneUpdates();
    final state = AppState(appearance: appearance, updates: updates);
    addTearDown(() {
      state.dispose();
      appearance.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.light),
        builder: (_, child) => LocalUpdateNotice(state: state, child: child!),
        home: const Text('Home'),
      ),
    );
    updates.minimumVersion = Version.parse('0.1.5');
    await updates.check();
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsNothing);
    expect(find.text('Later'), findsNothing);
    expect(find.textContaining('0.1.5 or later'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Download update'), findsOneWidget);
    updates.minimumVersion = null;
    updates.installedYanked = true;
    await updates.check();
    await tester.pumpAndSettle();
    expect(find.textContaining('withdrawn'), findsOneWidget);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets(
    'phone About pushes an update page with retry, progress and install',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final before = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = before);
      final appearance = ORAppearance();
      final updates = _PhoneUpdates();
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(state: state, child: const AboutPage()),
        ),
      );
      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();
      expect(find.byType(UpdatePage), findsOneWidget);
      expect(find.byType(ORDialog), findsNothing);
      expect(find.textContaining('0.1.4'), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Phone improvements'), findsOneWidget);
      await tester.tap(find.text('Download update'));
      await tester.pump();
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        .42,
      );
      updates.ready();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue installation'));
      expect(updates.installed, isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(AboutPage), findsOneWidget);
    },
  );

  for (final version in ['0.1.1', '0.1.2']) {
    testWidgets('real release notes use the original dialog on $version', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final demoBefore = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = demoBefore);
      final appearance = ORAppearance();
      final updates = ReleaseUpdates(
        platform: TargetPlatform.macOS,
        includePreviews: true,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: version,
          buildNumber: '3',
        ),
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'tag_name': 'v0.1.2',
                  'prerelease': true,
                  'body': 'Notes from the release',
                  'assets': [
                    {'name': 'open-remote-macos-arm64.zip'},
                  ],
                },
              ]),
            ),
            200,
          ),
        ),
      );
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(
            state: state,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showUpdateDialog(context),
                  child: const Text('Show update'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Show update'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('update-rocket')), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(find.textContaining('Notes from the release'), findsOneWidget);
      expect(
        find.widgetWithText(
          ORButton,
          version == '0.1.1' ? 'Download update' : 'Check for updates',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('only the release notes scroll inside the update dialog', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 612);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showUpdateDialog(context),
              child: const Text('Show update'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Show update'));
    await tester.pumpAndSettle();

    final position = tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position;
    expect(position.maxScrollExtent, 0);

    tester.view.physicalSize = const Size(960, 350);
    await tester.pumpAndSettle();
    expect(position.maxScrollExtent, greaterThan(0));

    final title = find.text('A new version is available');
    final version = find.text('Update to v0.2.0 (42)');
    final restart = find.widgetWithText(ORButton, 'Restart to update');
    final notes = find.textContaining('Phones can now be controlled');
    final scrollbar = find.byType(Scrollbar);
    final scrollbarBounds = tester.getRect(scrollbar);
    expect(tester.widget<Scrollbar>(scrollbar).controller!.position, position);
    expect(scrollbarBounds.top, greaterThan(tester.getRect(version).bottom));
    expect(scrollbarBounds.bottom, lessThan(tester.getRect(restart).top));
    expect(scrollbarBounds.right, lessThan(tester.getRect(restart).right));

    final fixedWidgets = [title, version, find.text('Later'), restart];
    final originalPositions = fixedWidgets.map(tester.getTopLeft).toList();
    final notesTop = tester.getTopLeft(notes).dy;
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: scrollbarBounds.center,
        scrollDelta: const Offset(0, 60),
      ),
    );
    await tester.pumpAndSettle();

    expect(position.pixels, greaterThan(0));
    expect(tester.getTopLeft(notes).dy, lessThan(notesTop));
    expect(fixedWidgets.map(tester.getTopLeft).toList(), originalPositions);
    expect(restart.hitTestable(), findsOneWidget);
  });

  testWidgets(
    'iOS UpdatePage renders Markdown notes and unified 前往发布页 without downloading',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final before = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = before);

      Uri? opened;
      var assetRequests = 0;
      final appearance = ORAppearance();
      final updates = ReleaseUpdates(
        platform: TargetPlatform.iOS,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: '0.1.6',
          buildNumber: '93',
        ),
        client: UnsignedFeed(MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'tag_name': 'v0.2.0',
                    'prerelease': false,
                    'draft': false,
                    'body': '## 更新内容\n- **iOS** changelog entry',
                    'assets': <Object>[],
                  },
                ]),
              ),
              200,
            );
          }
          assetRequests++;
          return http.Response('', 500);
        })),
        openExternalUrl: (uri) async {
          opened = uri;
          return true;
        },
      );
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(state: state, child: const AboutPage()),
        ),
      );
      await updates.check();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('about-update-dot')), findsOneWidget);

      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();
      expect(find.byType(UpdatePage), findsOneWidget);
      expect(find.text('发现新版本 v0.2.0'), findsOneWidget);
      expect(find.text('更新内容'), findsOneWidget);
      expect(
        find.textContaining('iOS changelog entry', findRichText: true),
        findsOneWidget,
      );
      const expectedUrl =
          'https://github.com/pepedd864/open-remote-releases/releases/tag/v0.2.0';
      expect(find.text('前往发布页'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      await tester.tap(find.text('前往发布页'));
      await tester.pump();
      expect(opened, Uri.parse(expectedUrl));
      expect(assetRequests, 0);
      expect(updates.transfer, UpdateTransfer.idle);
    },
  );

  testWidgets(
    'iOS UpdatePage shows up-to-date status when no newer release exists',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final before = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = before);

      final appearance = ORAppearance();
      final upToDate = ReleaseUpdates(
        platform: TargetPlatform.iOS,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: '0.2.0',
          buildNumber: '100',
        ),
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'tag_name': 'v0.2.0',
                  'prerelease': false,
                  'draft': false,
                  'body': 'Same version',
                  'assets': <Object>[],
                },
              ]),
            ),
            200,
          ),
        ),
      );
      final state = AppState(appearance: appearance, updates: upToDate);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(
            state: state,
            child: UpdatePage(updates: upToDate, prepareToQuit: () async {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('当前没有可用更新。'), findsOneWidget);
      expect(find.text('Same version'), findsOneWidget);
      expect(find.text('前往发布页'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );

  testWidgets(
    'Linux non-x86_64 update dialog shows release URL, copies on fallback, and opens release page',
    (tester) async {
      final before = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = before);

      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      Uri? opened;
      var allowOpen = false;
      final appearance = ORAppearance();
      final updates = ReleaseUpdates(
        platform: TargetPlatform.linux,
        installer: const ReleaseInstaller(
          TargetPlatform.linux,
          linuxArchitectureOverride: 'aarch64',
          linuxDebInstalledOverride: true,
        ),
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'openremote_app',
          version: '0.1.9',
          buildNumber: '106',
        ),
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'tag_name': 'v0.2.0',
                  'prerelease': false,
                  'draft': false,
                  'body': '### Linux\n- Support `arm64`',
                  'assets': [
                    {'name': 'open-remote-linux-x64.deb'},
                  ],
                },
              ]),
            ),
            200,
          ),
        ),
        openExternalUrl: (uri) async {
          opened = uri;
          return allowOpen;
        },
      );
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(
            state: state,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showUpdateDialog(context),
                  child: const Text('Show update'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Show update'));
      await tester.pumpAndSettle();

      const expectedUrl =
          'https://github.com/pepedd864/open-remote-releases/releases/tag/v0.2.0';
      expect(find.text('发现新版本 v0.2.0'), findsOneWidget);
      expect(find.text('Linux'), findsOneWidget);
      expect(
        find.textContaining('Support arm64', findRichText: true),
        findsOneWidget,
      );
      expect(find.text('前往发布页'), findsOneWidget);

      await tester.tap(find.text('前往发布页'));
      await tester.pump();
      expect(opened, Uri.parse(expectedUrl));
      expect(copied, [expectedUrl]);
      expect(find.textContaining('已复制更新地址'), findsOneWidget);

      allowOpen = true;
      await tester.tap(find.text('前往发布页'));
      await tester.pump();
      expect(opened, Uri.parse(expectedUrl));
      expect(copied, [expectedUrl]);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets(
    'Linux .deb update dialog shows fallback hint when pkexec is missing',
    (tester) async {
      final before = AppState.demoMode;
      AppState.demoMode = false;
      addTearDown(() => AppState.demoMode = before);
      final root = Directory.systemTemp.createTempSync('linux-dialog-test-');
      addTearDown(() => root.deleteSync(recursive: true));
      const payload = 'deb-bytes';
      final checksum = sha256.convert(utf8.encode(payload)).toString();

      final installer = _DialogLinuxInstaller(root);
      final appearance = ORAppearance();
      final updates = ReleaseUpdates(
        platform: TargetPlatform.linux,
        installer: installer,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'openremote_app',
          version: '0.1.9',
          buildNumber: '106',
        ),
        client: MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'tag_name': 'v0.2.0',
                    'prerelease': false,
                    'draft': false,
                    'body': 'Linux deb notes',
                    'assets': [
                      {'name': 'open-remote-linux-x64.deb'},
                    ],
                  },
                ]),
              ),
              200,
            );
          }
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            return http.Response('$checksum  open-remote-linux-x64.deb\n', 200);
          }
          return http.Response(payload, 200);
        }),
      );
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });

      await tester.runAsync(() async {
        await updates.check();
        await updates.download();
        await updates.install(() async {});
      });

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          home: AppScope(
            state: state,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showUpdateDialog(context),
                  child: const Text('Show update'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Show update'));
      await tester.pumpAndSettle();

      expect(find.textContaining('未安装图形授权工具'), findsOneWidget);
      expect(find.text('打开安装包位置'), findsOneWidget);
    },
  );

  testWidgets(
    'LocalUpdateNotice without Overlay renders iOS Markdown notes and inline copy fallback',
    (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final appearance = ORAppearance();
      final updates = ReleaseUpdates(
        platform: TargetPlatform.iOS,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: '0.1.0',
          buildNumber: '1',
        ),
        client: UnsignedFeed(
          MockClient(
            (_) async => http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'min_version': '0.2.0',
                  'releases': [
                    {
                      'tag_name': 'v0.2.0',
                      'prerelease': false,
                      'draft': false,
                      'body': '## 必须升级\n- 修复 **关键问题**',
                      'assets': <Object>[],
                    },
                  ],
                }),
              ),
              200,
            ),
          ),
        ),
        openExternalUrl: (_) async => false,
      );
      final state = AppState(appearance: appearance, updates: updates);
      addTearDown(() {
        state.dispose();
        appearance.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ORTheme.build(brightness: Brightness.light),
          builder: (_, child) => LocalUpdateNotice(state: state, child: child!),
          home: const Text('Home'),
        ),
      );
      await updates.check();
      await tester.pumpAndSettle();

      const expectedUrl =
          'https://github.com/pepedd864/open-remote-releases/releases/tag/v0.2.0';
      expect(find.text('Home'), findsNothing);
      expect(find.text('必须升级'), findsOneWidget);
      expect(find.text('前往发布页'), findsOneWidget);

      await tester.tap(find.text('前往发布页'));
      await tester.pumpAndSettle();
      expect(copied, [expectedUrl]);
      expect(find.textContaining('已复制更新地址'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

class _DialogLinuxInstaller extends ReleaseInstaller {
  _DialogLinuxInstaller(this.root)
    : super(
        TargetPlatform.linux,
        linuxArchitectureOverride: 'x86_64',
        linuxDebInstalledOverride: true,
        findExecutable: (name) async =>
            name == 'xdg-open' ? '/usr/bin/xdg-open' : null,
        runProcess: (executable, arguments) async => ProcessResult(
          0,
          0,
          'openremote-desktop\n0.2.0\namd64\n',
          '',
        ),
        startDetachedProcess: (_, _) async {},
      );

  final Directory root;

  @override
  Future<Directory> downloadDirectory() async {
    final dir = Directory('${root.path}/openremote-update-cache');
    await dir.create(recursive: true);
    return dir;
  }

  @override
  Future<Directory?> existingDownloadDirectory() async {
    final dir = Directory('${root.path}/openremote-update-cache');
    return await dir.exists() ? dir : null;
  }
}
