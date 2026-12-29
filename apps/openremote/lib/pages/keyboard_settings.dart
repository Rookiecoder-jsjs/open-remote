// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, mapEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../keyboard.dart';
import '../mobile_input.dart';
import '../permissions.dart';
import '../remote_keys.dart';
import '../strings.dart';

String get _thisOs => switch (defaultTargetPlatform) {
      TargetPlatform.macOS => 'macos',
      TargetPlatform.windows => 'windows',
      TargetPlatform.linux => 'linux',
      _ => 'other',
    };

bool get _mac => defaultTargetPlatform == TargetPlatform.macOS;

/// 设置 › 键盘: on desktop shows this side's shortcuts, system shortcuts with
/// exceptions, and key maps; on mobile (`mobile: true`) shows external keyboard
/// layout and the shared key maps backed by the exact same [KeyboardSettings].
class KeyboardSection extends StatefulWidget {
  const KeyboardSection({
    super.key,
    this.settings,
    this.mobile = false,
    this.mobileSettings,
  });

  /// Shared settings; a fresh copy read from storage when null.
  final KeyboardSettings? settings;

  /// Mobile mode: hides desktop-only local/system shortcut tables and adds the
  /// external keyboard layout picker alongside the shared Mac/Windows maps.
  final bool mobile;

  /// Optional per-device mobile input settings (created and loaded if null).
  final MobileInputSettings? mobileSettings;

  @override
  State<KeyboardSection> createState() => _KeyboardSectionState();
}

class _KeyboardSectionState extends State<KeyboardSection> {
  late final KeyboardSettings _k = widget.settings ?? KeyboardSettings();
  MobileInputSettings? _ownedMobile;
  MobileInputSettings? get _mobile =>
      widget.mobileSettings ?? _ownedMobile;

  @override
  void initState() {
    super.initState();
    unawaited(_k.load());
    if (widget.mobile && widget.mobileSettings == null) {
      _ownedMobile = MobileInputSettings();
      unawaited(_ownedMobile!.load());
    }
  }

  @override
  void dispose() {
    if (widget.settings == null) _k.dispose();
    _ownedMobile?.dispose();
    super.dispose();
  }

  Future<void> _setSendShortcuts(bool on) async {
    _k.update(() => _k.sendSystemShortcuts = on);
    if (on && _mac && !(await ORRemote.hostPermissions()).input && mounted) {
      await showKeyboardPermissionDialog(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final listenable = _mobile == null
        ? _k
        : Listenable.merge([_k, _mobile!]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final names = {
          LocalShortcut.nextDisplay: s.nextScreen,
          LocalShortcut.miniWindow: s.miniWindowShortcut,
          LocalShortcut.toggleView: s.toggleViewShortcut,
          LocalShortcut.toolbar: s.toolbarShortcut,
          LocalShortcut.annotate: s.annotateShortcut,
          LocalShortcut.fullScreen: s.fullScreenShortcut,
          LocalShortcut.togglePointerLock: s.togglePointerLockShortcut,
        };
        final showWindows = widget.mobile || _thisOs != 'windows';
        final showMac = widget.mobile || _thisOs != 'macos';
        Widget capsLockMap({required bool toWindows}) => ORListRow(
          title: toWindows ? s.macCapsLock : 'Caps Lock',
          trailing: SizedBox(
            width: 166,
            child: Row(children: [
              Icon(Icons.arrow_forward_rounded, size: 16, color: context.or.colors.textTertiary),
              const SizedBox(width: ORSpace.sm),
              Flexible(child: Text(toWindows ? 'Caps Lock' : s.macCapsLock, style: t.label)),
            ]),
          ),
        );
        return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (widget.mobile && _mobile != null) ...[
            ORListGroup(
              header: s.externalKeyboardLayout,
              footer: s.externalKeyboardLayoutHint,
              children: [
                Padding(
                  padding: const EdgeInsets.all(ORSpace.md),
                  child: ORSegmented<ExternalKeyboardLayout>(
                    value: _mobile!.keyboardLayout,
                    onChanged: (v) => _mobile!.update(() => _mobile!.keyboardLayout = v),
                    segments: [
                      ORSegment(value: ExternalKeyboardLayout.auto, label: s.layoutAuto),
                      ORSegment(value: ExternalKeyboardLayout.pc, label: s.layoutPc),
                      ORSegment(value: ExternalKeyboardLayout.mac, label: s.layoutMac),
                    ],
                  ),
                ),
              ],
            ),
          ],
          if (!widget.mobile) ...[
            ORListGroup(
              header: s.localShortcuts,
              footer: s.localShortcutsHint,
              children: [
                for (final l in LocalShortcut.values.where((l) => l.available))
                  ORListRow(
                    title: names[l]!,
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (_k.local[l] != l.byDefault)
                        ORIconButton(
                          icon: Icons.restart_alt_rounded,
                          tooltip: s.restoreDefault,
                          size: 28,
                          onPressed: () => _k.update(() => _k.local[l] = l.byDefault),
                        ),
                      ComboRecorder(
                        combo: _k.local[l]!,
                        needsModifier: true,
                        onChanged: (c) => _k.update(() => _k.local[l] = c),
                      ),
                    ]),
                  ),
              ],
            ),
            const SizedBox(height: ORSpace.lg),
            ORListGroup(header: s.systemShortcutsSection, children: [
              ORListRow(
                title: s.sendShortcuts,
                subtitle: s.sendShortcutsHint,
                trailing: ORSwitch(value: _k.sendSystemShortcuts, onChanged: _setSendShortcuts),
              ),
              ORListRow(
                title: s.shortcutExceptions,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(s.shortcutExceptionsCount(_k.exceptions.length), style: t.caption),
                  const SizedBox(width: ORSpace.sm),
                  ORButton(
                    label: s.configure,
                    variant: ORButtonVariant.secondary,
                    size: ORButtonSize.small,
                    onPressed: () => showShortcutExceptionsDialog(context, _k),
                  ),
                ]),
              ),
            ]),
          ],
          if (showWindows) ...[
            const SizedBox(height: ORSpace.lg),
            ORListGroup(
              header: s.mapToWindows,
              footer: s.mapToWindowsHint,
              children: [
                for (final (role, label) in [
                  (KeyRole.meta, 'Command ⌘'),
                  (KeyRole.alt, 'Option ⌥'),
                  (KeyRole.control, 'Control ⌃'),
                  (KeyRole.backspace, 'Delete ⌫'),
                  (KeyRole.delete, s.fnDelete),
                ])
                  _MapRow(
                    label: label,
                    value: _k.toWindows[role]!,
                    options: KeyRole.deletes.contains(role)
                        ? const [(KeyRole.backspace, 'Backspace'), (KeyRole.delete, 'Delete')]
                        : const [(KeyRole.meta, 'Win'), (KeyRole.alt, 'Alt'), (KeyRole.control, 'Ctrl')],
                    onChanged: (v) => _k.update(() => _k.toWindows[role] = v),
                  ),
                if (_mac) capsLockMap(toWindows: true),
                _RestoreRow(
                  label: s.restoreKeyMap,
                  enabled: !mapEquals(_k.toWindows, defaultToWindows),
                  onTap: () => _k.update(() => _k.toWindows = Map.of(defaultToWindows)),
                ),
              ],
            ),
          ],
          if (showMac) ...[
            const SizedBox(height: ORSpace.lg),
            ORListGroup(
              header: s.mapToMac,
              footer: s.mapToMacHint,
              children: [
                for (final (role, label) in [(KeyRole.meta, 'Win'), (KeyRole.alt, 'Alt'), (KeyRole.control, 'Ctrl')])
                  _MapRow(
                    label: label,
                    value: _k.toMac[role]!,
                    options: const [
                      (KeyRole.meta, 'Command ⌘'),
                      (KeyRole.alt, 'Option ⌥'),
                      (KeyRole.control, 'Control ⌃'),
                    ],
                    onChanged: (v) => _k.update(() => _k.toMac[role] = v),
                  ),
                if (_thisOs == 'windows') capsLockMap(toWindows: false),
                _RestoreRow(
                  label: s.restoreKeyMap,
                  enabled: !mapEquals(_k.toMac, defaultToMac),
                  onTap: () => _k.update(() => _k.toMac = Map.of(defaultToMac)),
                ),
              ],
            ),
          ],
        ]);
      },
    );
  }
}

/// Mobile route for editing the shared [KeyboardSettings] and external
/// keyboard layout, reused from both app Settings and session Peripherals.
class MobileKeyboardSettingsPage extends StatelessWidget {
  const MobileKeyboardSettingsPage({
    super.key,
    this.settings,
    this.mobileSettings,
  });

  final KeyboardSettings? settings;
  final MobileInputSettings? mobileSettings;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    return Scaffold(
      backgroundColor: c.background,
      appBar: ORTopBar.page(compact: true, title: Text(s.keyboard)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                ORSpace.lg,
                ORSpace.lg,
                ORSpace.lg,
                ORSpace.xl,
              ),
              children: [
                KeyboardSection(
                  mobile: true,
                  settings: settings,
                  mobileSettings: mobileSettings,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// "Command ⌘  →  [Win ▾]".
class _MapRow extends StatelessWidget {
  const _MapRow({required this.label, required this.value, required this.options, required this.onChanged});
  final String label;
  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final current = options.firstWhere((o) => o.$1 == value, orElse: () => options.first);
    return ORListRow(
      title: label,
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.arrow_forward_rounded, size: 16, color: c.textTertiary),
        const SizedBox(width: ORSpace.sm),
        Builder(
          builder: (anchor) => ORSelectField(
            width: 140,
            value: current.$2,
            onTap: () => showOUPopover<void>(anchor, builder: (context) => ORMenuPanel(width: 160, entries: [
                  for (final (v, l) in options)
                    ORMenuItem(
                      label: l,
                      checked: v == value,
                      onTap: () {
                        Navigator.pop(context);
                        onChanged(v);
                      },
                    ),
                ])),
          ),
        ),
      ]),
    );
  }
}

class _RestoreRow extends StatelessWidget {
  const _RestoreRow({required this.label, required this.enabled, required this.onTap});
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ORListRow(
        title: label,
        trailing: ORButton(
          label: S.of(context).restoreDefault,
          variant: ORButtonVariant.secondary,
          size: ORButtonSize.small,
          onPressed: enabled ? onTap : null,
        ),
      );
}

/// Key caps that record a new combination when clicked: the next key
/// pressed with its modifiers; Esc cancels.
class ComboRecorder extends StatefulWidget {
  const ComboRecorder({super.key, required this.combo, required this.onChanged, this.needsModifier = false});
  final KeyCombo? combo;
  final ValueChanged<KeyCombo> onChanged;
  final bool needsModifier;

  @override
  State<ComboRecorder> createState() => _ComboRecorderState();
}

class _ComboRecorderState extends State<ComboRecorder> {
  final _focus = FocusNode(debugLabel: 'combo recorder');
  bool _recording = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus && _recording) setState(() => _recording = false);
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _key(FocusNode node, KeyEvent e) {
    if (!_recording) return KeyEventResult.ignored;
    if (e is! KeyDownEvent) return KeyEventResult.handled;
    final code = remoteKeyCode(e.physicalKey);
    if (code == null || KeyMods.of(code) != 0) return KeyEventResult.handled;
    final k = HardwareKeyboard.instance;
    final mods = (k.isControlPressed ? KeyMods.ctrl : 0) |
        (k.isAltPressed ? KeyMods.alt : 0) |
        (k.isShiftPressed ? KeyMods.shift : 0) |
        (k.isMetaPressed ? KeyMods.meta : 0);
    if (code == 'Escape' && mods == 0) {
      setState(() => _recording = false);
      _focus.unfocus();
      return KeyEventResult.handled;
    }
    if (widget.needsModifier && mods & (KeyMods.ctrl | KeyMods.alt | KeyMods.meta) == 0) {
      setState(() => _problem = S.of(context).shortcutNeedsModifier);
      return KeyEventResult.handled;
    }
    setState(() {
      _recording = false;
      _problem = null;
    });
    _focus.unfocus();
    widget.onChanged(KeyCombo(mods, code));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    final t = context.or.text;
    return Focus(
      focusNode: _focus,
      onKeyEvent: _key,
      child: ORPressable(
        onTap: () {
          setState(() {
            _recording = true;
            _problem = null;
          });
          _focus.requestFocus();
        },
        semanticLabel: widget.combo?.caps(mac: _mac).join(' ') ?? s.addCombo,
        builder: (context, st) => AnimatedContainer(
          duration: ORMotion.fast,
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          decoration: BoxDecoration(
            color: _recording ? c.accentSoft : (st.hovered ? c.hover : Colors.transparent),
            borderRadius: BorderRadius.circular(ORRadius.sm + 1),
            border: Border.all(color: _recording ? c.accent : Colors.transparent),
          ),
          child: _recording
              ? Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(_problem ?? s.pressNewShortcut,
                      style: t.caption.copyWith(color: _problem == null ? c.accent : c.warning)),
                )
              : widget.combo == null
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      child: Text(s.addCombo, style: t.label.copyWith(color: c.accent)),
                    )
                  : ORKeyCaps(keys: widget.combo!.caps(mac: _mac)),
        ),
      ),
    );
  }
}

/// 配置快捷键: which combinations stay on this side while system shortcuts
/// go to the remote. Common system shortcuts as switches, plus any
/// recorded ones.
Future<void> showShortcutExceptionsDialog(BuildContext context, KeyboardSettings settings) => showOUDialog(
      context,
      builder: (context) => _ExceptionsDialog(settings: settings),
    );

class _ExceptionsDialog extends StatelessWidget {
  const _ExceptionsDialog({required this.settings});
  final KeyboardSettings settings;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final presets = systemShortcutsFor(_mac ? 'macos' : 'windows');
    return ORDialog(
      scrollBody: false,
      width: 460,
      title: s.exceptionsTitle,
      closeTooltip: s.done,
      child: ListenableBuilder(
        listenable: settings,
        builder: (context, _) {
          final custom = settings.exceptions.where((e) => !presets.contains(e)).toList();
          return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(s.exceptionsHint, style: t.caption),
            const SizedBox(height: ORSpace.md),
            Flexible(
              child: SingleChildScrollView(
                primary: false,
                child: ORListGroup(children: [
                  for (final combo in presets)
                    ORListRow(
                      title: combo.caps(mac: _mac).join(' '),
                      trailing: ORSwitch(
                        value: settings.exceptions.contains(combo),
                        onChanged: (on) => settings.update(
                            () => on ? settings.exceptions.add(combo) : settings.exceptions.remove(combo)),
                      ),
                    ),
                  for (final combo in custom)
                    ORListRow(
                      title: combo.caps(mac: _mac).join(' '),
                      trailing: ORButton(
                        label: s.remove,
                        variant: ORButtonVariant.ghost,
                        size: ORButtonSize.small,
                        onPressed: () => settings.update(() => settings.exceptions.remove(combo)),
                      ),
                    ),
                  ORListRow(
                    title: s.addCombo,
                    trailing: ComboRecorder(
                      combo: null,
                      onChanged: (c) => settings.update(() => settings.exceptions.add(c)),
                    ),
                  ),
                ]),
              ),
            ),
          ]);
        },
      ),
    );
  }
}

/// macOS: system shortcuts need Accessibility to be taken from the system.
Future<void> showKeyboardPermissionDialog(BuildContext context) {
  final s = S.of(context);
  return showPermissionGuideDialog(
    context,
    kind: HostPermissionKind.input,
    title: s.keyboardPermissionTitle,
    reason: s.keyboardPermissionBody,
    icon: Icons.keyboard_outlined,
  );
}
