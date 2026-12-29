// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/keyboard.dart';
import 'package:shared_preferences/shared_preferences.dart';

KeyPipeline _pipe({String viewer = 'macos', String? host = 'windows', KeyboardSettings? settings}) =>
    KeyPipeline(settings: settings ?? KeyboardSettings(), viewerOs: viewer, hostOs: host);

/// The codes sent for a sequence of (code, down).
List<String> _sent(KeyPipeline p, List<(String, bool)> keys, {bool passthrough = false}) => [
      for (final (code, down) in keys)
        switch (p.handle(code, down: down, passthrough: passthrough)) {
          SendKey(:final code, :final down) => '${down ? '+' : '-'}$code',
          RunLocal(:final shortcut) => 'local:${shortcut.name}',
          KeepLocal() => 'keep',
          DropKey() => 'drop',
        },
    ];

void main() {
  group('mapKey', () {
    test('defaults send keys as they are', () {
      for (final code in ['MetaLeft', 'MetaRight', 'AltLeft', 'ControlRight', 'Backspace', 'Delete', 'KeyA']) {
        expect(mapKey(code, defaultToWindows), code);
        expect(mapKey(code, defaultToMac), code);
      }
    });

    test('keeps left and right apart', () {
      final map = {...defaultToWindows, KeyRole.meta: KeyRole.control};
      expect(mapKey('MetaLeft', map), 'ControlLeft');
      expect(mapKey('MetaRight', map), 'ControlRight');
      expect(mapKey('ControlLeft', map), 'ControlLeft');
    });

    test('swaps the delete keys', () {
      final map = {...defaultToWindows, KeyRole.backspace: KeyRole.delete, KeyRole.delete: KeyRole.backspace};
      expect(mapKey('Backspace', map), 'Delete');
      expect(mapKey('Delete', map), 'Backspace');
    });

    test('only Mac→Windows and Windows→Mac are mapped', () {
      final s = KeyboardSettings()
        ..toWindows[KeyRole.meta] = KeyRole.control
        ..toMac[KeyRole.control] = KeyRole.meta;
      expect(keyMapFor(s, 'macos', 'windows')[KeyRole.meta], KeyRole.control);
      expect(keyMapFor(s, 'windows', 'macos')[KeyRole.control], KeyRole.meta);
      expect(keyMapFor(s, 'macos', 'macos'), isEmpty);
      expect(keyMapFor(s, 'windows', 'windows'), isEmpty);
      expect(keyMapFor(s, 'macos', null), isEmpty);
    });
  });

  group('KeyCombo', () {
    test('encodes and decodes', () {
      const c = KeyCombo(KeyMods.ctrl | KeyMods.alt, 'KeyU');
      expect(KeyCombo.decode(c.encode()), c);
      expect(KeyCombo.decode('x:KeyU'), isNull);
      expect(KeyCombo.decode('99:KeyU'), isNull);
      expect(KeyCombo.decode('3:'), isNull);
    });

    test('a lone modifier matches either side', () {
      const win = KeyCombo(0, 'MetaLeft');
      expect(win.matches(0, 'MetaRight'), isTrue);
      expect(win.matches(KeyMods.meta, 'MetaLeft'), isTrue);
      expect(win.matches(KeyMods.shift, 'MetaLeft'), isFalse);
      expect(win.matches(0, 'KeyD'), isFalse);
    });

    test('caps', () {
      const c = KeyCombo(KeyMods.alt | KeyMods.shift, 'KeyV');
      expect(c.caps(mac: true), ['⌥', '⇧', 'V']);
      expect(c.caps(mac: false), ['Alt', 'Shift', 'V']);
    });
  });

  group('KeyPipeline', () {
    test('maps Command to Ctrl for Windows and releases what it pressed', () {
      final s = KeyboardSettings()..toWindows[KeyRole.meta] = KeyRole.control;
      final p = _pipe(settings: s);
      expect(_sent(p, [('MetaLeft', true), ('KeyC', true), ('KeyC', false), ('MetaLeft', false)]),
          ['+ControlLeft', '+KeyC', '-KeyC', '-ControlLeft']);
    });

    test('a release matches its press when the map changes in between', () {
      final s = KeyboardSettings();
      final p = _pipe(settings: s);
      expect(_sent(p, [('MetaLeft', true)]), ['+MetaLeft']);
      s.toWindows[KeyRole.meta] = KeyRole.alt;
      expect(_sent(p, [('MetaLeft', false)]), ['-MetaLeft']);
      expect(_sent(p, [('MetaLeft', true)]), ['+AltLeft']);
    });

    test('local shortcuts stay here, with their repeats and release', () {
      final p = _pipe();
      expect(
        _sent(p, [('AltLeft', true), ('ShiftLeft', true), ('KeyV', true), ('KeyV', false)]),
        ['+AltLeft', '+ShiftLeft', 'local:toggleView', 'drop'],
      );
      expect(p.handle('KeyV', down: true), isA<RunLocal>());
      expect(p.handle('KeyV', down: true, repeat: true), isA<DropKey>());
    });

    test('local shortcuts match on the keys pressed here, before mapping', () {
      final s = KeyboardSettings()..toWindows[KeyRole.control] = KeyRole.meta;
      final p = _pipe(settings: s);
      expect(_sent(p, [('AltLeft', true), ('ShiftLeft', true), ('KeyV', true)]),
          ['+AltLeft', '+ShiftLeft', 'local:toggleView']);
    });

    test('exceptions apply only while system shortcuts go to the remote', () {
      final s = KeyboardSettings()..exceptions.add(const KeyCombo(KeyMods.meta, 'Tab'));
      final p = _pipe(settings: s);
      expect(_sent(p, [('MetaLeft', true), ('Tab', true), ('Tab', false)], passthrough: true),
          ['+MetaLeft', 'keep', 'keep']);
      expect(_sent(p, [('Tab', true), ('Tab', false)]), ['+Tab', '-Tab']);
    });

    test('remote copy/paste modifier follows the mapping and the host', () {
      final s = KeyboardSettings()..toWindows[KeyRole.meta] = KeyRole.control;
      final win = _pipe(settings: s);
      win.handle('MetaLeft', down: true);
      expect(win.remoteCommandHeld, isTrue);

      final plain = _pipe();
      plain.handle('MetaLeft', down: true);
      // Command is Win on Windows: no copy there.
      expect(plain.remoteCommandHeld, isFalse);

      final mac = _pipe(viewer: 'windows', host: 'macos');
      mac.handle('ControlLeft', down: true);
      expect(mac.remoteCommandHeld, isFalse);
      final macMapped = _pipe(
          viewer: 'windows', host: 'macos', settings: KeyboardSettings()..toMac[KeyRole.control] = KeyRole.meta);
      macMapped.handle('ControlLeft', down: true);
      expect(macMapped.remoteCommandHeld, isTrue);

      final unknown = _pipe(host: null);
      unknown.handle('MetaLeft', down: true);
      expect(unknown.remoteCommandHeld, isTrue);
    });

    test('a second press of a held key counts as a repeat', () {
      final p = _pipe();
      expect(_sent(p, [('MetaLeft', true), ('MetaLeft', true), ('MetaLeft', false)]),
          ['+MetaLeft', '+MetaLeft', '-MetaLeft']);
    });

    test('Ctrl+Alt+F toggles full screen here on Windows and Linux only', () {
      for (final (platform, local) in [
        (TargetPlatform.windows, true),
        (TargetPlatform.linux, true),
        (TargetPlatform.macOS, false),
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        final p = _pipe();
        p.handle('ControlLeft', down: true);
        p.handle('AltLeft', down: true);
        final action = p.handle('KeyF', down: true);
        expect(action is RunLocal && action.shortcut == LocalShortcut.fullScreen, local);
        expect(p.handle('KeyF', down: false), local ? isA<DropKey>() : isA<SendKey>());
      }
      debugDefaultTargetPlatformOverride = null;
    });

    test('Ctrl+Alt+Enter / Control+Option+Return matches togglePointerLock on all desktop OSes', () {
      for (final platform in [
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        final p = _pipe();
        p.handle('ControlLeft', down: true);
        p.handle('AltLeft', down: true);
        final action = p.handle('Enter', down: true);
        expect(action is RunLocal && action.shortcut == LocalShortcut.togglePointerLock, isTrue);
        expect(p.handle('Enter', down: true, repeat: true), isA<DropKey>());
        expect(p.handle('Enter', down: false), isA<DropKey>());
      }
      debugDefaultTargetPlatformOverride = null;
    });

    test('systemMods matches local shortcut even when modifiers were held before focus', () {
      final p = _pipe();
      final action = p.handle(
        'Enter',
        down: true,
        systemMods: KeyMods.ctrl | KeyMods.alt,
      );
      expect(action is RunLocal && action.shortcut == LocalShortcut.togglePointerLock, isTrue);
      expect(p.handle('Enter', down: false), isA<DropKey>());
    });

    test('keys of shortcuts without a feature go to the remote', () {
      final p = _pipe();
      p.handle('ControlLeft', down: true);
      expect(p.handle('Backslash', down: true), isA<SendKey>());
    });

    test('reset forgets held keys', () {
      final p = _pipe();
      p.handle('MetaLeft', down: true);
      p.reset();
      expect(p.mods, 0);
      expect(p.remoteCommandHeld, isFalse);
    });
  });

  group('KeyboardSettings', () {
    test('round-trips through JSON and ignores bad values', () {
      final s = KeyboardSettings()
        ..local[LocalShortcut.toggleView] = const KeyCombo(KeyMods.ctrl, 'KeyM')
        ..toWindows[KeyRole.meta] = KeyRole.control
        ..toWindows[KeyRole.delete] = KeyRole.backspace
        ..toMac[KeyRole.control] = KeyRole.meta
        ..sendSystemShortcuts = false
        ..exceptions.add(const KeyCombo(KeyMods.meta, 'Space'));
      final copy = KeyboardSettings()..applyJson(jsonDecode(jsonEncode(s.toJson())));
      expect(copy.local[LocalShortcut.toggleView], const KeyCombo(KeyMods.ctrl, 'KeyM'));
      expect(copy.toWindows, s.toWindows);
      expect(copy.toMac, s.toMac);
      expect(copy.sendSystemShortcuts, isFalse);
      expect(copy.exceptions, {const KeyCombo(KeyMods.meta, 'Space')});

      final bad = KeyboardSettings()
        ..applyJson({
          'toWindows': {'meta': 'backspace', 'delete': 'meta'},
          'local': {'toggleView': 'nope'},
          'exceptions': ['1:Tab', 42],
        });
      expect(bad.toWindows, defaultToWindows);
      expect(bad.local[LocalShortcut.toggleView], LocalShortcut.toggleView.byDefault);
      expect(bad.exceptions, {const KeyCombo(KeyMods.ctrl, 'Tab')});
      expect(bad.sendSystemShortcuts, isTrue);
    });

    test('persists', () async {
      SharedPreferences.setMockInitialValues({});
      final s = KeyboardSettings();
      s.update(() => s.toMac[KeyRole.alt] = KeyRole.meta);
      await Future<void>.delayed(Duration.zero);
      final again = KeyboardSettings();
      await again.load();
      expect(again.toMac[KeyRole.alt], KeyRole.meta);
    });
  });
}
