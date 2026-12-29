// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'process_session_window.dart';

/// Keyboard settings of the controlling side (设置 › 键盘) and the
/// pipeline every key of a session goes through before it is sent:
///
/// physical key → this side's own shortcut or an exception (stays here) →
/// mapped for the remote's system (Command → Win …, left and right kept
/// apart) → sent as a `KeyboardEvent.code` name.
///
/// The hosts and the protocol are unchanged: they get ordinary key names.

/// Modifier bits of a [KeyCombo].
abstract final class KeyMods {
  static const ctrl = 1, alt = 2, shift = 4, meta = 8;

  /// The bit of a modifier key ('ControlLeft' …), 0 for other keys.
  static int of(String code) => switch (code) {
        'ControlLeft' || 'ControlRight' => ctrl,
        'AltLeft' || 'AltRight' => alt,
        'ShiftLeft' || 'ShiftRight' => shift,
        'MetaLeft' || 'MetaRight' => meta,
        _ => 0,
      };

  /// The modifiers among [codes].
  static int ofAll(Iterable<String> codes) => codes.fold(0, (m, c) => m | of(c));
}

/// A key with the modifiers held: ⌃⌥U is (ctrl|alt, 'KeyU'). A modifier on
/// its own (the Win key) is (0, 'MetaLeft') and matches either side.
@immutable
class KeyCombo {
  const KeyCombo(this.mods, this.key);
  final int mods;
  final String key;

  bool get modifierOnly => KeyMods.of(key) != 0;

  bool matches(int mods, String code) {
    if (modifierOnly) return KeyMods.of(code) == KeyMods.of(key) && (mods & ~KeyMods.of(key)) == this.mods;
    return code == key && mods == this.mods;
  }

  String encode() => '$mods:$key';

  static KeyCombo? decode(Object? raw) {
    if (raw is! String) return null;
    final i = raw.indexOf(':');
    final mods = int.tryParse(i < 0 ? '' : raw.substring(0, i));
    final key = i < 0 ? '' : raw.substring(i + 1);
    if (mods == null || mods < 0 || mods > 15 || key.isEmpty || key.length > 24) return null;
    return KeyCombo(mods, key);
  }

  Map<String, Object> toNative() => {'mods': mods, 'key': key};

  /// Key caps to show: ['⌃', '⌥', 'U'] on a Mac, ['Ctrl', 'Alt', 'U']
  /// elsewhere.
  List<String> caps({required bool mac}) => [
        if (mods & KeyMods.ctrl != 0) mac ? '⌃' : 'Ctrl',
        if (mods & KeyMods.alt != 0) mac ? '⌥' : 'Alt',
        if (mods & KeyMods.shift != 0) mac ? '⇧' : 'Shift',
        if (mods & KeyMods.meta != 0) mac ? '⌘' : 'Win',
        keyLabel(key, mac: mac),
      ];

  @override
  bool operator ==(Object other) => other is KeyCombo && other.mods == mods && other.key == key;

  @override
  int get hashCode => Object.hash(mods, key);

  @override
  String toString() => encode();
}

/// A key's label on a cap.
String keyLabel(String code, {required bool mac}) {
  if (code.startsWith('Key') && code.length == 4) return code.substring(3);
  if (code.startsWith('Digit') && code.length == 6) return code.substring(5);
  return switch (code) {
    'MetaLeft' || 'MetaRight' => mac ? '⌘' : 'Win',
    'ControlLeft' || 'ControlRight' => mac ? '⌃' : 'Ctrl',
    'AltLeft' || 'AltRight' => mac ? '⌥' : 'Alt',
    'ShiftLeft' || 'ShiftRight' => mac ? '⇧' : 'Shift',
    'Space' => 'Space',
    'Tab' => mac ? '⇥' : 'Tab',
    'Escape' => mac ? 'esc' : 'Esc',
    'Enter' => mac ? '↩' : 'Enter',
    'Backspace' => mac ? '⌫' : 'Backspace',
    'Delete' => mac ? '⌦' : 'Del',
    'CapsLock' => mac ? 'Caps Lock ⇪' : 'Caps Lock',
    'ArrowUp' => '↑',
    'ArrowDown' => '↓',
    'ArrowLeft' => '←',
    'ArrowRight' => '→',
    'Backslash' => r'\',
    'Slash' => '/',
    'Comma' => ',',
    'Period' => '.',
    'Minus' => '-',
    'Equal' => '=',
    'Semicolon' => ';',
    'Quote' => "'",
    'Backquote' => '`',
    'BracketLeft' => '[',
    'BracketRight' => ']',
    _ => code,
  };
}

/// This side's own shortcuts: always kept here, never sent.
enum LocalShortcut {
  nextDisplay(KeyCombo(KeyMods.alt | KeyMods.meta, 'KeyN')),

  /// 进入/退出小窗 ⌃⌥U (no mini window yet: setting only).
  miniWindow(KeyCombo(KeyMods.ctrl | KeyMods.alt, 'KeyU')),

  /// 切换观看/操控 ⌥⇧V.
  toggleView(KeyCombo(KeyMods.alt | KeyMods.shift, 'KeyV')),

  /// 观看模式显示/隐藏工具栏 ⌃\ (setting only for now).
  toolbar(KeyCombo(KeyMods.ctrl, 'Backslash')),

  /// 观看模式开关批注 ⌥⇧D (no annotation yet: setting only).
  annotate(KeyCombo(KeyMods.alt | KeyMods.shift, 'KeyD')),

  /// 进入/退出全屏 Ctrl+Alt+F on Windows and Linux. macOS has its own (fn F).
  fullScreen(KeyCombo(KeyMods.ctrl | KeyMods.alt, 'KeyF')),

  /// 锁定/解锁被控端鼠标 ⌃⌥↩ (macOS) / Ctrl+Alt+Enter (Windows/Linux).
  togglePointerLock(KeyCombo(KeyMods.ctrl | KeyMods.alt, 'Enter'));

  const LocalShortcut(this.byDefault);
  final KeyCombo byDefault;

  /// Shortcuts without a feature behind them yet are not offered, and their
  /// keys go to the remote like any other.
  bool get available => switch (this) {
    nextDisplay || toggleView || togglePointerLock => true,
    fullScreen =>
      defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux,
    miniWindow || toolbar || annotate => false,
  };
}

/// What a key stands for when mapping: the three modifiers (either side)
/// and the two delete keys.
abstract final class KeyRole {
  static const meta = 'meta', alt = 'alt', control = 'control', backspace = 'backspace', delete = 'delete';

  /// (role, 'Left'/'Right'/'') of a key, or null for keys never mapped.
  static (String, String)? of(String code) => switch (code) {
        'MetaLeft' => (meta, 'Left'),
        'MetaRight' => (meta, 'Right'),
        'AltLeft' => (alt, 'Left'),
        'AltRight' => (alt, 'Right'),
        'ControlLeft' => (control, 'Left'),
        'ControlRight' => (control, 'Right'),
        'Backspace' => (backspace, ''),
        'Delete' => (delete, ''),
        _ => null,
      };

  /// The key for [role] on [side] (modifiers default to the left one).
  static String code(String role, String side) {
    final s = side.isEmpty ? 'Left' : side;
    return switch (role) {
      meta => 'Meta$s',
      alt => 'Alt$s',
      control => 'Control$s',
      backspace => 'Backspace',
      _ => 'Delete',
    };
  }

  static const modifiers = [meta, alt, control];
  static const deletes = [backspace, delete];
}

/// Default maps: a Mac controlling Windows (Command → Win, Option → Alt,
/// Control → Ctrl, Delete → Backspace, Fn+Delete → Delete), and Windows
/// controlling a Mac (Win → Command, Alt → Option, Ctrl → Control).
const defaultToWindows = {
  KeyRole.meta: KeyRole.meta,
  KeyRole.alt: KeyRole.alt,
  KeyRole.control: KeyRole.control,
  KeyRole.backspace: KeyRole.backspace,
  KeyRole.delete: KeyRole.delete,
};
const defaultToMac = {
  KeyRole.meta: KeyRole.meta,
  KeyRole.alt: KeyRole.alt,
  KeyRole.control: KeyRole.control,
};

/// Layout of a physical keyboard attached to a phone or tablet.
enum ExternalKeyboardLayout {
  auto,
  pc,
  mac;

  static ExternalKeyboardLayout parse(Object? raw) => switch (raw) {
    'pc' => ExternalKeyboardLayout.pc,
    'mac' => ExternalKeyboardLayout.mac,
    _ => ExternalKeyboardLayout.auto,
  };
}

/// Resolves the effective controlling OS used by [keyMapFor] when mapping keys.
/// Desktop OSes keep their own platform; Android/iOS map external keyboards
/// according to [layout] (or [detectedLayout] when [layout] is `auto`).
String effectiveViewerOsForKeyboard(
  String viewerOs, {
  ExternalKeyboardLayout layout = ExternalKeyboardLayout.auto,
  String? detectedLayout,
}) {
  if (viewerOs != 'android' && viewerOs != 'ios') return viewerOs;
  return switch (layout) {
    ExternalKeyboardLayout.pc => 'windows',
    ExternalKeyboardLayout.mac => 'macos',
    ExternalKeyboardLayout.auto =>
      (detectedLayout == 'macos' || detectedLayout == 'windows')
          ? detectedLayout!
          : 'windows',
  };
}

/// The map for a session from [viewerOs] to [hostOs] ('macos', 'windows' …);
/// other pairs send keys as they are.
Map<String, String> keyMapFor(
  KeyboardSettings s,
  String viewerOs,
  String? hostOs, {
  ExternalKeyboardLayout layout = ExternalKeyboardLayout.auto,
  String? detectedLayout,
}) {
  final effective = effectiveViewerOsForKeyboard(
    viewerOs,
    layout: layout,
    detectedLayout: detectedLayout,
  );
  if (effective == 'macos' && hostOs == 'windows') return s.toWindows;
  if ((effective == 'windows' || effective == 'linux') && hostOs == 'macos') {
    return s.toMac;
  }
  return const {};
}

/// The key sent for [code] under [map].
String mapKey(String code, Map<String, String> map) {
  final role = KeyRole.of(code);
  if (role == null) return code;
  final target = map[role.$1];
  if (target == null || target == role.$1) return code;
  return KeyRole.code(target, role.$2);
}

/// Common system shortcuts offered in 配置快捷键, for this side's system.
List<KeyCombo> systemShortcutsFor(String viewerOs) => viewerOs == 'macos'
    ? const [
        KeyCombo(0, 'CapsLock'),
        KeyCombo(KeyMods.meta, 'Tab'),
        KeyCombo(KeyMods.meta, 'Space'),
        KeyCombo(KeyMods.ctrl, 'Space'),
        KeyCombo(KeyMods.ctrl, 'ArrowUp'),
        KeyCombo(KeyMods.ctrl, 'ArrowDown'),
        KeyCombo(KeyMods.ctrl, 'ArrowLeft'),
        KeyCombo(KeyMods.ctrl, 'ArrowRight'),
        KeyCombo(KeyMods.meta | KeyMods.shift, 'Digit3'),
        KeyCombo(KeyMods.meta | KeyMods.shift, 'Digit4'),
        KeyCombo(KeyMods.meta | KeyMods.shift, 'Digit5'),
        KeyCombo(KeyMods.meta, 'KeyQ'),
        KeyCombo(KeyMods.meta, 'KeyH'),
        KeyCombo(KeyMods.meta, 'KeyM'),
        KeyCombo(KeyMods.meta | KeyMods.alt, 'Escape'),
      ]
    : const [
        KeyCombo(0, 'CapsLock'),
        KeyCombo(0, 'MetaLeft'),
        KeyCombo(KeyMods.alt, 'Tab'),
        KeyCombo(KeyMods.ctrl, 'Escape'),
        KeyCombo(KeyMods.alt, 'F4'),
        KeyCombo(KeyMods.alt, 'Escape'),
        KeyCombo(KeyMods.ctrl | KeyMods.shift, 'Escape'),
        KeyCombo(KeyMods.meta, 'KeyD'),
        KeyCombo(KeyMods.meta, 'KeyE'),
        KeyCombo(KeyMods.meta, 'KeyR'),
        KeyCombo(KeyMods.meta, 'Tab'),
      ];

/// 设置 › 键盘, kept in SharedPreferences (shared by the main window and
/// the session windows; each reads it when a session starts or the window
/// comes back to the front).
class KeyboardSettings extends ChangeNotifier {
  KeyboardSettings();

  static const _prefsKey = 'keyboard.settings';

  Map<LocalShortcut, KeyCombo> local = {for (final l in LocalShortcut.values) l: l.byDefault};
  Map<String, String> toWindows = Map.of(defaultToWindows);
  Map<String, String> toMac = Map.of(defaultToMac);

  /// 发送系统快捷键到被控端: the default for new sessions.
  bool sendSystemShortcuts = true;

  /// Combinations kept here while system shortcuts go to the remote.
  Set<KeyCombo> exceptions = {};

  /// The local shortcut [mods]+[code] stands for, if any.
  LocalShortcut? localFor(int mods, String code) {
    for (final e in local.entries) {
      if (e.key.available && e.value.matches(mods, code)) return e.key;
    }
    return null;
  }

  bool isException(int mods, String code) => exceptions.any((e) => e.matches(mods, code));

  Map<String, Object> toJson() => {
        'local': {for (final e in local.entries) e.key.name: e.value.encode()},
        'toWindows': toWindows,
        'toMac': toMac,
        'sendSystemShortcuts': sendSystemShortcuts,
        'exceptions': [for (final e in exceptions) e.encode()],
      };

  void applyJson(Object? raw) {
    if (raw is! Map) return;
    final l = raw['local'];
    local = {for (final s in LocalShortcut.values) s: s.byDefault};
    if (l is Map) {
      for (final s in LocalShortcut.values) {
        final combo = KeyCombo.decode(l[s.name]);
        if (combo != null) local[s] = combo;
      }
    }
    // Each key's saved target, if it is one the key may map to.
    Map<String, String> roles(Object? m, Map<String, String> defaults, List<String> targets) => {
          for (final e in defaults.entries)
            e.key: m is Map && targets.contains(m[e.key]) ? m[e.key] as String : e.value,
        };
    toWindows = {
      ...roles(raw['toWindows'], {for (final r in KeyRole.modifiers) r: defaultToWindows[r]!}, KeyRole.modifiers),
      ...roles(raw['toWindows'], {for (final r in KeyRole.deletes) r: defaultToWindows[r]!}, KeyRole.deletes),
    };
    toMac = roles(raw['toMac'], defaultToMac, KeyRole.modifiers);
    sendSystemShortcuts = raw['sendSystemShortcuts'] != false;
    final ex = raw['exceptions'];
    exceptions = {
      if (ex is List)
        for (final e in ex.map(KeyCombo.decode)) ?e,
    };
  }

  /// Reads the saved settings (again, after another window changed them).
  Future<void> load() async {
    final before = jsonEncode(toJson());
    try {
      final child = ProcessSessionWindows.child;
      final String? raw;
      if (child != null) {
        raw = await child.preference('preference.read', _prefsKey) as String?;
      } else {
        final p = await SharedPreferences.getInstance();
        await p.reload();
        raw = p.getString(_prefsKey);
      }
      if (raw != null) applyJson(jsonDecode(raw));
    } catch (_) {
      // No storage (tests) or a damaged value: defaults.
    }
    if (jsonEncode(toJson()) != before) notifyListeners();
  }

  /// Changes and saves.
  void update(VoidCallback change) {
    change();
    notifyListeners();
    final data = jsonEncode(toJson());
    final child = ProcessSessionWindows.child;
    if (child != null) {
      child.preference('preference.write', _prefsKey, data).ignore();
    } else {
      unawaited(SharedPreferences.getInstance().then(
        (p) => p.setString(_prefsKey, data),
        onError: (Object _) => false,
      ));
    }
  }
}

/// What to do with one key event.
sealed class KeyAction {
  const KeyAction();
}

/// Send [code] (already mapped) to the remote.
class SendKey extends KeyAction {
  const SendKey(this.code, this.down);
  final String code;
  final bool down;
}

/// One of this side's shortcuts was pressed: run it, send nothing.
class RunLocal extends KeyAction {
  const RunLocal(this.shortcut);
  final LocalShortcut shortcut;
}

/// Leave the key to this side (an exception, or the release of a key that
/// was kept here).
class KeepLocal extends KeyAction {
  const KeepLocal();
}

/// The keys of one session: what is held here, what was sent for each
/// held key (so a release matches its press even if settings change in
/// between), and which presses stayed here.
class KeyPipeline {
  KeyPipeline({
    required this.settings,
    required this.viewerOs,
    this.hostOs,
    this.externalLayout = ExternalKeyboardLayout.auto,
    this.detectedLayout,
  });

  final KeyboardSettings settings;
  final String viewerOs;

  /// The remote's system; null: unknown (keys go as they are).
  String? hostOs;

  /// External keyboard layout when [viewerOs] is `'android'` or `'ios'`.
  ExternalKeyboardLayout externalLayout;

  /// Auto-detected layout (`'macos'` or `'windows'`) from the attached device.
  String? detectedLayout;

  Map<String, String> get _activeMap => keyMapFor(
    settings,
    viewerOs,
    hostOs,
    layout: externalLayout,
    detectedLayout: detectedLayout,
  );

  final _down = <String>{};
  final _sent = <String, String>{};
  final _kept = <String>{};
  final _ran = <String>{};

  /// Modifiers held here.
  int get mods => KeyMods.ofAll(_down);

  /// The remote's copy/paste modifier is held there (Ctrl on Windows,
  /// Command on a Mac, either when unknown), after mapping.
  bool get remoteCommandHeld {
    final sent = _sent.values;
    final ctrl = sent.contains('ControlLeft') || sent.contains('ControlRight');
    final meta = sent.contains('MetaLeft') || sent.contains('MetaRight');
    return switch (hostOs) {
      'windows' || 'linux' => ctrl,
      'macos' => meta,
      _ => ctrl || meta,
    };
  }

  /// [passthrough]: system shortcuts go to the remote now, so exceptions
  /// apply. [systemMods]: optional live modifier bitmask from the OS/Flutter
  /// keyboard state, merged when matching local shortcuts so combos remain
  /// reliable even if a modifier was pressed before focus arrived.
  KeyAction handle(
    String code, {
    required bool down,
    bool repeat = false,
    bool passthrough = false,
    int systemMods = 0,
  }) {
    if (down) {
      final again = repeat || _down.contains(code);
      final held = mods & ~KeyMods.of(code);
      final localHeld = (mods | systemMods) & ~KeyMods.of(code);
      _down.add(code);
      if (again) {
        if (_ran.contains(code)) return const DropKey();
        if (_kept.contains(code)) return const KeepLocal();
        if (code == 'CapsLock') return const DropKey();
        final sent = _sent[code];
        return SendKey(sent ?? mapKey(code, _activeMap), true);
      }
      final local = settings.localFor(localHeld, code);
      if (local != null) {
        _ran.add(code);
        return RunLocal(local);
      }
      if (passthrough && settings.isException(held, code)) {
        _kept.add(code);
        return const KeepLocal();
      }
      final mapped = mapKey(code, _activeMap);
      _sent[code] = mapped;
      return SendKey(mapped, true);
    }
    _down.remove(code);
    if (_ran.remove(code)) return const DropKey();
    if (_kept.remove(code)) return const KeepLocal();
    final sent = _sent.remove(code);
    // A release without a press here (it was pressed before the window had
    // focus): send it anyway so nothing stays stuck there.
    return SendKey(sent ?? mapKey(code, _activeMap), false);
  }

  /// Focus left: everything counts as released (the remote is told to
  /// release all separately).
  void reset() {
    _down.clear();
    _sent.clear();
    _kept.clear();
    _ran.clear();
  }
}

/// The repeat or release of a local shortcut's key: nothing to do.
class DropKey extends KeyAction {
  const DropKey();
}
