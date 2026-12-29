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
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: ORTheme.build(brightness: Brightness.dark),
  home: home,
);

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      '${platform.name} PhoneSessionPage keeps screen awake during active session and restores on pause/PiP/dispose',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(844, 390);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const remote = MethodChannel('openremote_native/remote');
        const sessionWindow = MethodChannel('openremote/session_window');
        final messenger = tester.binding.defaultBinaryMessenger;
        final awakeCalls = <Object?>[];

        messenger.setMockMethodCallHandler(remote, (call) async {
          if (call.method == 'viewerStart') {
            return {'id': 'awake-1', 'textureId': 1};
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(remote, null));
        messenger.setMockMethodCallHandler(sessionWindow, (call) async {
          if (call.method == 'keepSessionAwake') {
            awakeCalls.add(call.arguments);
          } else if (call.method == 'capabilities') {
            return {'pip': true};
          }
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(sessionWindow, null),
        );

        await tester.pumpWidget(
          _app(
            const PhoneSessionPage(
              deviceName: 'Mac Mini',
              landscape: true,
              remote: RemoteTarget(
                server: 'https://remote.example.com',
                token: 'tok',
                source: 'phone',
                target: 'mac-1',
                mode: 'control',
                platform: 'macos',
                unlockOwner: 'owner@example.com',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(awakeCalls, [true]);

        // Backgrounding releases keep-awake; resuming restores it.
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(awakeCalls, [true, false]);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(awakeCalls, [true, false, true]);

        // Entering PiP releases keep-awake; exiting PiP restores it.
        await messenger.handlePlatformMessage(
          sessionWindow.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('pictureInPictureChanged', true),
          ),
          (_) {},
        );
        await tester.pump();
        expect(awakeCalls, [true, false, true, false]);

        await messenger.handlePlatformMessage(
          sessionWindow.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('pictureInPictureChanged', false),
          ),
          (_) {},
        );
        await tester.pump();
        expect(awakeCalls, [true, false, true, false, true]);

        // Leaving session releases keep-awake.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(awakeCalls, [true, false, true, false, true, false]);
      },
    );
  }
}
