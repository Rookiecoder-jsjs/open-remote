// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/pages/device_tools.dart';
import 'package:openremote_app/pages/terminal_page.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Desktop and mobile terminal resources are self-contained', () async {
    for (final mobile in [false, true]) {
      final html = await terminalHtml(mobile: mobile);
      expect(html, contains('window.mobile=$mobile;'));
      expect(html, contains("connect-src 'none'"));
      expect(html, contains('data:font/woff2;base64,d09GMg'));
      expect(
        html,
        contains('new UnicodeGraphemesAddon.UnicodeGraphemesAddon()'),
      );
      expect(html, contains('registerOscHandler(52'));
      expect(html, contains('RESIZE_DEBOUNCE_MS'));
      expect(html, contains("window.addEventListener('resize', scheduleResize)"));
      expect(html, contains("case 'resize':scheduleResize();break;"));
      expect(html, contains('snapshot:true'));
      expect(html, contains('pendingChunks'));
      expect(html, contains("bridge('screenReady'"));
      expect(html, isNot(contains('/*SCRIPTS*/')));
      expect(html, isNot(contains('<script src=')));
      expect(
        RegExp('</script>', caseSensitive: false).allMatches(html).length,
        1,
      );
    }
  });
  test(
    'Windows loads only inline assets and escapes installed font names',
    () async {
      const native = MethodChannel('openremote_native');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(native, (call) async {
        expect(call.method, 'terminalFonts');
        return ['My Mono', '</script><script>unsafe()'];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));
      final html = await terminalHtml(mobile: false, windowsNonce: 'fixture');
      expect(html, contains('window.chrome.webview.postMessage'));
      expect(html, contains('window.terminalFonts=["My Mono",'));
      expect(html, contains(r'\u003c/script>'));
      expect(html, contains('registerCharacterJoiner(operators)'));
      expect(html, contains('deregisterCharacterJoiner(joiner)'));
      expect(html, isNot(contains('<script>unsafe()')));
    },
  );
  test('macOS native bridge wires webkit.messageHandlers without WKUserScript', () async {
    final html = await terminalHtml(mobile: false, macNative: true);
    expect(
      html,
      contains('window.webkit.messageHandlers.TerminalBridge.postMessage'),
    );
    expect(html, isNot(contains('<script src=')));
  });
  test(
    'retired approval preferences do not gate authenticated device sessions',
    () async {
      for (final approval in [false, true]) {
        for (final legacy in [false, true]) {
          SharedPreferences.setMockInitialValues({
            'host.requireApproval': approval,
            'terminalEnabled': legacy,
          });
          final appearance = ORAppearance();
          final state = AppState(appearance: appearance);
          await state.restore();
          final source = 'b' * 32;
          final event = <String, Object?>{
            'kind': 'request',
            'mode': 'terminal',
            'source': source,
            'verified': true,
          };
          expect(await state.requestTerminalAccess('account', {
            ...event, 'account': true,
          }), isTrue);
          expect(await state.requestTerminalAccess('lan:paired', event, local: true), isTrue);
          expect(state.incomingTerminal, isNull);
          expect(await state.requestTerminalAccess('assist', {
            ...event, 'assist': true,
          }), isFalse);
          expect(await state.requestTerminalAccess('self', {
            ...event, 'account': true, 'source': state.client.device!.id,
          }), isFalse);
          expect(await state.requestTerminalAccess('unknown', {
            ...event, 'account': true, 'source': '',
          }), isFalse);
          state.dispose();
          appearance.dispose();
        }
      }
    },
  );
  test('local confirmation persists and applies to each account and LAN terminal', () async {
    SharedPreferences.setMockInitialValues({'host.confirmRemoteAccess': true});
    final appearance = ORAppearance();
    final state = AppState(appearance: appearance);
    addTearDown(appearance.dispose);
    addTearDown(state.dispose);
    await state.restore();
    expect(state.requireApproval, isTrue);
    final event = <String, Object?>{
      'kind': 'request', 'mode': 'terminal', 'source': 'a' * 32, 'verified': true,
    };
    for (final local in [false, true]) {
      final id = local ? 'lan:terminal' : 'account';
      final e = {...event, 'account': !local};
      final first = state.requestTerminalAccess(id, e, local: local);
      final pending = state.incomingTerminal!;
      await state.answerRequest('terminal', request: pending);
      expect(await first, isTrue);
      final second = state.requestTerminalAccess(id, e, local: local);
      await state.answerRequest('terminal', request: pending);
      expect(state.incomingTerminal, isNotNull);
      await state.answerRequest('deny', request: state.incomingTerminal);
      expect(await second, isFalse);
    }
    await state.setRequireApproval(false);
    expect(await state.requestTerminalAccess('direct', {...event, 'account': true}), isTrue);
    expect((await SharedPreferences.getInstance()).getBool('host.confirmRemoteAccess'), isFalse);
  });
  test('direct access requires the right service, transport and verification', () {
    for (final (service, mode) in [
      (HostService.desktop, 'view'),
      (HostService.desktop, 'control'),
      (HostService.files, 'files'),
      (HostService.terminal, 'terminal'),
    ]) {
      for (final local in [false, true]) {
        final request = <String, Object?>{
          'kind': 'request',
          'mode': mode,
          if (!local) 'account': true,
          'verified': true,
        };
        expect(service.canAccept(request, local: local), isTrue);
        // A verified LAN desktop with approval on already passed the handoff prompt.
        expect(service.canAccept(request, local: local, requireApproval: true),
            local && service == HostService.desktop);
        expect(service.canAccept({...request, 'verified': false}, local: local, requireApproval: true),
            isFalse);
        expect(service.canAccept(request, local: !local), isFalse);
        for (final other in HostService.values.where((v) => v != service)) {
          expect(other.canAccept(request, local: local), isFalse);
        }
        for (final invalid in [
          {...request, 'verified': false},
          {...request}..remove('verified'),
          {...request, 'assist': true},
          {...request, 'kind': 'connected'},
          {...request, 'mode': 'unknown'},
        ]) {
          expect(service.canAccept(invalid, local: local), isFalse);
        }
      }
    }
  });
  test('verified assistance covers only the requested desktop or files mode', () {
    for (final (service, mode) in [
      (HostService.desktop, 'control'),
      (HostService.desktop, 'view'),
      (HostService.files, 'files'),
    ]) {
      final request = <String, Object?>{
        'kind': 'request',
        'mode': mode,
        'assist': true,
        'verified': true,
      };
      expect(service.canAccept(request, local: false), isTrue);
      expect(service.canAccept(request, local: false, requireApproval: true), isFalse);
      expect(service.canAccept(request, local: true), isFalse);
      for (final other in HostService.values.where((v) => v != service)) {
        expect(other.canAccept(request, local: false), isFalse);
      }
      for (final invalid in [
        {...request, 'verified': false},
        {...request, 'verified': 'true'},
        {...request}..remove('verified'),
        {...request, 'account': true},
        {...request, 'assist': false},
        {...request, 'mode': 'terminal'},
      ]) {
        expect(service.canAccept(invalid, local: false), isFalse);
      }
    }
    expect(HostService.terminal.canAccept({
      'kind': 'request', 'mode': 'terminal', 'assist': true, 'verified': true,
    }, local: false), isFalse);
  });
  test('Phone and desktop offer one primary terminal action', () {
    for (final phone in [true, false]) {
      final list = deviceToolOrder(phone);
      expect(list.take(3), contains(DeviceTool.terminal));
      expect(list.where((tool) => tool == DeviceTool.terminal), hasLength(1));
    }
  });
}
