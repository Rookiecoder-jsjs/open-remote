// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'awdl_notice.dart';
import 'macos_app.dart';
import 'state.dart';
import 'strings.dart';

enum HostPermissionKind { screen, input, fullDisk }

typedef _HostPermissionStatus = ({
  bool screen,
  bool input,
  bool fullDisk,
  bool screenPending,
});

bool get _isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
bool get _isWindows =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// Unified permission guidance dialog shared by incoming control, wireless
/// second display, keyboard shortcut settings and Settings › 安全.
///
/// Polls live status while open so Accessibility and Full Disk Access complete
/// in place and Screen Recording offers one-click relaunch once toggled on.
Future<void> showPermissionGuideDialog(
  BuildContext context, {
  required HostPermissionKind kind,
  String? title,
  String? reason,
  IconData? icon,
}) => showOUDialog<void>(
  context,
  builder: (_) => _PermissionGuideDialog(
    kind: kind,
    title: title,
    reason: reason,
    icon: icon,
  ),
);

final _permissionRefreshSignal = ValueNotifier<int>(0);

/// Unified host setup checklist used on first launch/login (macOS permissions,
/// or the Windows service and virtual display) and from the macOS main-window
/// missing-permission banner.
Future<void> showHostPermissionsChecklistDialog(BuildContext context) async {
  await showOUDialog<void>(context, builder: (_) => const _HostSetupDialog());
  _permissionRefreshSignal.value++;
}

/// One-time post-login guidance when this computer is not fully set up to be
/// controlled: a missing macOS permission, or no Windows service. "稍后"
/// records the prompt so later launches stay quiet; Settings › 安全 (and
/// [HostPermissionBanner] on macOS) remain available.
abstract final class HostPermissionGuide {
  static const _macPromptedKey = 'mac.hostPermissionsPrompted';
  static const _windowsPromptedKey = 'windows.hostSetupPrompted';
  static Future<bool>? _active;

  static bool get supported =>
      (_isMacOS || _isWindows) && ORRemote.supported && !AppState.demoMode;

  /// Returns whether the dialog was shown.
  static Future<bool> onLogin(BuildContext context) {
    if (!supported) return Future.value(false);
    return _active ??= _offer(context).whenComplete(() {
      _active = null;
    });
  }

  static Future<bool> _needed() async {
    if (_micNeedsDriver(await ORRemote.hostMicrophoneSetupIssue())) return true;
    if (_isWindows) {
      // An installed but outdated service is left to Settings, so an app
      // update never interrupts with this dialog.
      final service = await ORRemote.hostService();
      return service != null && !service.installed;
    }
    final granted = await ORRemote.hostPermissions();
    return !(granted.screen && granted.input && granted.fullDisk) ||
        await AWDLGuide.needsSetup();
  }

  static Future<bool> _offer(BuildContext context) async {
    try {
      final key = _isWindows ? _windowsPromptedKey : _macPromptedKey;
      final store = await SharedPreferences.getInstance();
      if (store.getBool(key) == true || !await _needed()) return false;
      await store.setBool(key, true);
      await AWDLGuide.markOffered();
      if (!context.mounted) return false;
      await showHostPermissionsChecklistDialog(context);
      return true;
    } on Exception {
      // Storage or native channel failures should not block app startup.
      return false;
    }
  }
}

bool _micNeedsDriver(String? issue) =>
    issue == 'windows-virtual-device-missing' || issue == 'no-virtual-device';

Widget _grantedBadge(BuildContext context, {String? label}) {
  final c = context.or.colors;
  final s = S.of(context);
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(Icons.check_circle_rounded, size: 16, color: c.online),
      const SizedBox(width: 4),
      Text(
        label ?? s.permissionGranted,
        style: context.or.text.label.copyWith(color: c.online),
      ),
    ],
  );
}

class _PermissionGuideDialog extends StatefulWidget {
  const _PermissionGuideDialog({
    required this.kind,
    this.title,
    this.reason,
    this.icon,
  });

  final HostPermissionKind kind;
  final String? title;
  final String? reason;
  final IconData? icon;

  @override
  State<_PermissionGuideDialog> createState() => _PermissionGuideDialogState();
}

class _PermissionGuideDialogState extends State<_PermissionGuideDialog>
    with WidgetsBindingObserver {
  _HostPermissionStatus? _granted;
  Timer? _poll;

  bool get _isScreen => widget.kind == HostPermissionKind.screen;
  bool get _isFullDisk => widget.kind == HostPermissionKind.fullDisk;

  @override
  void initState() {
    super.initState();
    if (!ORRemote.supported) return;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _refresh() async {
    final granted = await ORRemote.hostPermissions();
    if (!mounted || granted == _granted) return;
    setState(() => _granted = granted);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    final t = context.or.text;
    final granted = _granted;
    final isGranted =
        granted != null &&
        switch (widget.kind) {
          HostPermissionKind.screen => granted.screen,
          HostPermissionKind.input => granted.input,
          HostPermissionKind.fullDisk => granted.fullDisk,
        };
    final isPending = _isScreen && granted?.screenPending == true;
    final defaultIcon = switch (widget.kind) {
      HostPermissionKind.screen => Icons.screen_share_outlined,
      HostPermissionKind.input => Icons.mouse_outlined,
      HostPermissionKind.fullDisk => Icons.folder_outlined,
    };
    final rowTitle = switch (widget.kind) {
      HostPermissionKind.screen => s.screenRecording,
      HostPermissionKind.input => s.accessibility,
      HostPermissionKind.fullDisk => s.fullDiskAccess,
    };
    final rowSubtitle = isPending
        ? s.reopenToApplyHint
        : switch (widget.kind) {
            HostPermissionKind.screen => s.screenRecordingHint,
            HostPermissionKind.input => s.accessibilityHint,
            HostPermissionKind.fullDisk => s.fullDiskAccessHint,
          };
    final defaultReason = switch (widget.kind) {
      HostPermissionKind.screen => s.needScreenPermission,
      HostPermissionKind.input => s.needInputPermission,
      HostPermissionKind.fullDisk => s.needFullDiskPermission,
    };

    return ORDialog(
      icon: widget.icon ?? defaultIcon,
      title: widget.title ?? s.permissionTitle,
      width: 420,
      closeTooltip: s.done,
      actions: [
        ORButton(
          label: isGranted ? s.done : s.later,
          variant: isGranted
              ? ORButtonVariant.primary
              : ORButtonVariant.secondary,
          onPressed: () => Navigator.pop(context),
        ),
        if (!isGranted)
          ORButton(
            label: isPending ? s.reopen : s.openSystemSettings,
            onPressed: () {
              if (isPending) {
                unawaited(ORRemote.relaunch());
              } else {
                unawaited(
                  ORRemote.openPermissionSettings(
                    screen: _isScreen,
                    fullDisk: _isFullDisk,
                  ),
                );
              }
            },
          ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.reason ?? defaultReason,
            style: t.body.copyWith(color: c.textSecondary),
          ),
          const SizedBox(height: ORSpace.md),
          ORListGroup(
            children: [
              ORListRow(
                icon: defaultIcon,
                title: rowTitle,
                subtitle: rowSubtitle,
                trailing: isGranted ? _grantedBadge(context) : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HostSetupDialog extends StatefulWidget {
  const _HostSetupDialog();

  @override
  State<_HostSetupDialog> createState() => _HostSetupDialogState();
}

class _HostSetupDialogState extends State<_HostSetupDialog> {
  bool _hostReady = false;
  bool _awdlReady = !AWDLGuide.supported;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final complete = _hostReady && _awdlReady;
    return ORDialog(
      icon: Icons.verified_user_outlined,
      title: s.startupPermissionsTitle,
      width: 480,
      closeTooltip: s.done,
      actions: [
        ORButton(
          label: complete ? s.done : s.later,
          variant: complete
              ? ORButtonVariant.primary
              : ORButtonVariant.secondary,
          onPressed: () => Navigator.pop(context),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            s.hostSetupBody(windows: _isWindows),
            style: context.or.text.body.copyWith(
              color: context.or.colors.textSecondary,
            ),
          ),
          const SizedBox(height: ORSpace.md),
          HostPermissionRows(
            guide: true,
            onReady: (ready) => setState(() => _hostReady = ready),
          ),
          if (AWDLGuide.supported) ...[
            const SizedBox(height: ORSpace.md),
            _AWDLSetupRow(
              onReady: (ready) => setState(() => _awdlReady = ready),
            ),
          ],
        ],
      ),
    );
  }
}

/// The AirDrop helper's row in the setup dialog.
class _AWDLSetupRow extends StatefulWidget {
  const _AWDLSetupRow({required this.onReady});

  final ValueChanged<bool> onReady;

  @override
  State<_AWDLSetupRow> createState() => _AWDLSetupRowState();
}

class _AWDLSetupRowState extends State<_AWDLSetupRow> {
  bool? _ready;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final ready =
          (await MacApp.preferences()).awdlHelper == MacAWDLHelper.ready;
      if (!mounted) return;
      setState(() => _ready = ready);
      widget.onReady(ready);
    } on Exception {
      // The row stays hidden when the state cannot be read.
      if (mounted) widget.onReady(true);
    }
  }

  Future<void> _setUp() async {
    setState(() => _busy = true);
    await AWDLGuide.setUp(context);
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _ready;
    if (ready == null) return const SizedBox.shrink();
    final s = S.of(context);
    return ORListGroup(
      children: [
        ORListRow(
          icon: Icons.wifi_tethering_rounded,
          title: s.macPauseAWDL,
          subtitle: ready ? null : s.macAWDLNeedsSetup,
          trailing: ready
              ? _grantedBadge(context)
              : ORButton(
                  label: s.macAWDLSetup,
                  variant: ORButtonVariant.secondary,
                  size: ORButtonSize.small,
                  onPressed: _busy ? null : () => unawaited(_setUp()),
                ),
        ),
      ],
    );
  }
}

const _installSpinner = SizedBox(
  width: 18,
  height: 18,
  child: ORLoading(strokeWidth: 2),
);

typedef _InstallIssue = ({String code, int? number});

// Exit codes from winsvc.InstallExitCode. Tagged Win32 errors stay distinct
// from the small setup-stage codes and the PnP problem numbers.
_InstallIssue _displayIssue(int value) {
  if (value >= 1001 && value <= 1255) return (code: 'vdd_pnp', number: value - 1000);
  if ((value & 0x20000000) != 0) {
    return (code: 'vdd_driver', number: value >= 0xe0000000 ? value : value & 0xffff);
  }
  final code = switch (value) {
    10 => 'vdd_conflict',
    11 => 'cancelled',
    12 => 'access_denied',
    13 => 'files_missing',
    14 => 'vdd_restart',
    15 => 'vdd_arch',
    16 => 'vdd_package',
    17 => 'vdd_repair',
    18 => 'vdd_missing',
    19 => 'vdd_check',
    20 => 'vdd_config',
    21 => 'vdd_driver',
    22 => 'vdd_disable',
    23 => 'vdd_busy',
    _ => 'install_failed',
  };
  return (code: code, number: code == 'install_failed' ? value : null);
}

Widget _recheck(BuildContext context, VoidCallback? action) => ORIconButton(
  icon: Icons.refresh_rounded,
  tooltip: S.of(context).componentRecheck,
  size: 30,
  onPressed: action,
);

Future<void> _showDisplayConflictHelp(BuildContext context) => showOUDialog<void>(
  context,
  builder: (context) {
    final s = S.of(context);
    return ORDialog(
      icon: Icons.add_to_queue_outlined,
      title: s.displayConflictTitle,
      width: 460,
      closeTooltip: s.done,
      actions: [ORButton(label: s.ok, onPressed: () => Navigator.pop(context))],
      child: Text(s.displayConflictSteps, style: context.or.text.body),
    );
  },
);

/// Windows service and virtual display state for [HostPermissionRows].
mixin _HostServiceRows<T extends StatefulWidget> on State<T> {
  ({bool installed, bool running, bool virtualDisplay, bool needsUpdate, bool pathChanged})?
  _service;

  /// What is being installed ('service', 'vdd'), and what failed.
  String? _installing;
  final _failed = <String, _InstallIssue>{};
  int? _displayCheck;
  int _checkRevision = 0;
  bool _checking = false;

  Future<void> _refresh();

  bool get _displayReady =>
      _service?.virtualDisplay == true && _displayCheck == 0 && _failed['vdd'] == null;

  /// The installer sets the helper up, so a healthy one is not mentioned. A row
  /// that needed attention stays to confirm the result.
  bool _serviceNeededWork = false;

  bool get serviceReady => switch (_service) {
    final service? =>
      service.installed && service.running && !service.needsUpdate,
    null => false,
  };

  bool get serviceComplete => serviceReady && _displayReady && _installing == null;

  Future<void> refreshService({bool force = false}) async {
    if (!_isWindows || (_checking && !force)) return;
    final revision = ++_checkRevision;
    _checking = true;
    try {
      final service = await ORRemote.hostService();
      if (!mounted || revision != _checkRevision) return;
      var code = _displayCheck;
      if (force || code == null || service?.virtualDisplay != _service?.virtualDisplay) {
        code = await ORRemote.checkVirtualDisplay() ?? 19;
      }
      if (!mounted || revision != _checkRevision || (service == _service && code == _displayCheck)) return;
      setState(() {
        _service = service;
        _displayCheck = code;
        _serviceNeededWork |= service != null && !serviceReady;
      });
    } finally {
      if (revision == _checkRevision) _checking = false;
    }
  }

  Future<void> _recheckDisplay() async {
    if (_installing != null) return;
    setState(() => _installing = 'check');
    await refreshService(force: true);
    if (!mounted) return;
    setState(() {
      _installing = null;
      _failed.remove('vdd');
    });
    await _refresh();
  }

  Future<void> _install(String what) async {
    if (_installing != null) return;
    setState(() {
      _installing = what;
      _failed.remove(what);
    });
    _InstallIssue? failure;
    try {
      final ok = await ORRemote.installHostService(virtualDisplay: what == 'vdd');
      if (!ok) failure = (code: 'unknown', number: null);
    } on PlatformException catch (error) {
      final number = int.tryParse(error.message ?? '');
      failure = what == 'vdd' && error.code == 'install_failed' && number != null
          ? _displayIssue(number)
          : (code: error.code, number: number);
    }
    if (!mounted) return;
    await refreshService(force: true);
    if (!mounted) return;
    setState(() {
      _installing = null;
      if (failure case final issue?) _failed[what] = issue;
    });
    await _refresh();
  }

  List<Widget> serviceRows(BuildContext context) {
    final service = _service;
    if (service == null) return const [];
    final s = S.of(context);
    final check = _displayCheck ?? 19;
    final displayIssue = _failed['vdd'] ??
        (check == 0 ? (service.virtualDisplay ? null : _displayIssue(17)) : _displayIssue(check));
    final busy = _installing == 'vdd' || _installing == 'check';
    final canInstall = check == 18 || check == 17 || (check > 1000 && check <= 1255) ||
        (check == 0 && !service.virtualDisplay);
    final displayHint = switch (displayIssue?.code) {
      'vdd_missing' => s.virtualDisplayDriverHint,
      null => serviceComplete ? s.virtualDisplayReadyHint : s.displayNeedsService,
      _ => s.hostInstallError(displayIssue!),
    };
    Widget trailing(
      String what,
      String label, {
      required bool ready,
    }) => ready
        ? _grantedBadge(context, label: s.helperReady)
        : _installing == what
        ? _installSpinner
        : ORButton(
            label: label,
            variant: ORButtonVariant.secondary,
            size: ORButtonSize.small,
            onPressed: _installing != null ? null : () => unawaited(_install(what)),
          );
    return [
      if (_serviceNeededWork)
        ORListRow(
          icon: Icons.lock_person_outlined,
          title: s.secureDesktop,
          subtitle: !serviceReady && _failed['service'] != null
              ? s.hostInstallError(_failed['service']!)
              : service.pathChanged
              ? s.servicePathChanged
              : s.secureDesktopHint,
          trailing: trailing(
            'service',
            service.needsUpdate
                ? s.updateNow
                : service.installed
                ? s.repair
                : s.install,
            ready: serviceReady,
          ),
        ),
      ORListRow(
        icon: Icons.add_to_queue_outlined,
        title: s.virtualDisplayDriver,
        subtitle: busy ? (_installing == 'vdd' ? s.componentInstalling : s.componentRecheck) : displayHint,
        trailing: busy
            ? _installSpinner
            : Row(mainAxisSize: MainAxisSize.min, children: [
                if (displayIssue?.code == 'vdd_conflict')
                  ORButton(
                    label: s.displayConflictHelp,
                    variant: ORButtonVariant.secondary,
                    size: ORButtonSize.small,
                    onPressed: () => unawaited(_showDisplayConflictHelp(context)),
                  )
                else if (canInstall || serviceComplete)
                  trailing('vdd', check == 18 ? s.install : s.repair, ready: serviceComplete),
                _recheck(context, _installing == null ? _recheckDisplay : null),
              ]),
      ),
    ];
  }
}

/// Compact main-window reminder shown on macOS when any host permission is
/// missing, letting the user open the unified checklist anytime without
/// nagging with modal dialogs on every launch.
class HostPermissionBanner extends StatefulWidget {
  const HostPermissionBanner({super.key});

  @override
  State<HostPermissionBanner> createState() => _HostPermissionBannerState();
}

class _HostPermissionBannerState extends State<HostPermissionBanner>
    with WidgetsBindingObserver {
  _HostPermissionStatus? _granted;
  bool _dismissed = false;

  bool get _enabled => _isMacOS && HostPermissionGuide.supported;

  @override
  void initState() {
    super.initState();
    if (!_enabled) return;
    WidgetsBinding.instance.addObserver(this);
    _permissionRefreshSignal.addListener(_onSignal);
    unawaited(_refresh());
  }

  void _onSignal() => unawaited(_refresh());

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  @override
  void dispose() {
    if (_enabled) {
      _permissionRefreshSignal.removeListener(_onSignal);
      WidgetsBinding.instance.removeObserver(this);
    }
    super.dispose();
  }

  Future<void> _refresh() async {
    final granted = await ORRemote.hostPermissions();
    if (!mounted || granted == _granted) return;
    setState(() => _granted = granted);
  }

  Future<void> _openGuide() async {
    await showHostPermissionsChecklistDialog(context);
    if (mounted) unawaited(_refresh());
  }

  @override
  Widget build(BuildContext context) {
    final granted = _granted;
    if (!_enabled || _dismissed || granted == null) {
      return const SizedBox.shrink();
    }
    final s = S.of(context);
    final missing = [
      if (!granted.fullDisk) s.fullDiskAccess,
      if (!granted.screen) s.screenRecording,
      if (!granted.input) s.accessibility,
    ];
    if (missing.isEmpty) return const SizedBox.shrink();
    final c = context.or.colors;
    final t = context.or.text;
    return Padding(
      padding: const EdgeInsets.fromLTRB(ORSpace.lg, ORSpace.sm, ORSpace.lg, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: ORSpace.md,
          vertical: ORSpace.sm,
        ),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(ORRadius.md),
          border: Border.all(color: c.warning.withValues(alpha: 0.30)),
        ),
        child: Row(
          children: [
            Icon(Icons.shield_outlined, size: 17, color: c.warning),
            const SizedBox(width: ORSpace.sm),
            Expanded(
              child: Text(
                s.missingPermissionsBanner(missing),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.label.copyWith(color: c.textPrimary),
              ),
            ),
            const SizedBox(width: ORSpace.sm),
            ORButton(
              label: s.enablePermissions,
              variant: ORButtonVariant.secondary,
              size: ORButtonSize.small,
              onPressed: () => unawaited(_openGuide()),
            ),
            const SizedBox(width: ORSpace.xs),
            ORPressable(
              onTap: () => setState(() => _dismissed = true),
              semanticLabel: s.close,
              builder: (context, state) => Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  AppIcons.close,
                  size: 16,
                  color: state.hovered ? c.textPrimary : c.textTertiary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Settings › 安全: macOS permissions and desktop host setup.
/// Refreshes while shown.
class HostPermissionRows extends StatefulWidget {
  const HostPermissionRows({super.key, this.guide = false, this.onReady});

  /// Inside the setup dialog: no section header, and no Windows rows that
  /// never need an action.
  final bool guide;

  /// Whether every row is granted or installed.
  final ValueChanged<bool>? onReady;

  @override
  State<HostPermissionRows> createState() => _HostPermissionRowsState();
}

class _HostPermissionRowsState extends State<HostPermissionRows>
    with WidgetsBindingObserver, _HostServiceRows<HostPermissionRows> {
  _HostPermissionStatus? _granted;
  String? _micSetupIssue;
  String? _micInstallError;
  bool _installingMic = false;
  String? _micProgress;
  Timer? _micProgressPoll;
  int _refreshRevision = 0;

  bool get _micBusy => _installingMic || (_micProgress?.isNotEmpty ?? false);

  Timer? _poll;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    if (!ORRemote.supported) return;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _micProgressPoll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<void> _refresh() async {
    final revision = ++_refreshRevision;
    final granted = await ORRemote.hostPermissions();
    await refreshService();
    if (!mounted || revision != _refreshRevision) return;
    // A setup started remotely or from a previous dialog shares the same
    // native process. Reopening Settings must not offer a second install.
    final progress = _isWindows && !_installingMic
        ? await ORRemote.hostMicrophoneProgress()
        : null;
    final micSetupIssue = await ORRemote.hostMicrophoneSetupIssue();
    if (!mounted || revision != _refreshRevision) return;
    if (granted != _granted || micSetupIssue != _micSetupIssue ||
        (!_installingMic && progress != _micProgress)) {
      setState(() {
        _granted = granted;
        _micSetupIssue = micSetupIssue;
        if (!_installingMic) _micProgress = progress;
        if (micSetupIssue == null && !_micBusy) _micInstallError = null;
      });
    }
    final ready =
        granted.screen &&
        granted.input &&
        (!_isMacOS || granted.fullDisk) &&
        (!_isWindows || serviceComplete) &&
        !_micBusy && micSetupIssue == null && _micInstallError == null;
    if (ready != _ready) {
      _ready = ready;
      widget.onReady?.call(ready);
    }
  }

  Future<void> _installMicrophone({bool local = false}) async {
    if (_micBusy) return;
    final zip = local ? await OpenRemoteNative.pickCablePackage() : null;
    if (!mounted || _micBusy || (local && zip == null)) return;
    setState(() {
      _installingMic = true;
      _micProgress = local ? 'verify' : 'download 0 0';
      _micInstallError = null;
    });
    _micProgressPoll = _isWindows ? Timer.periodic(const Duration(milliseconds: 400), (_) async {
      final value = await ORRemote.hostMicrophoneProgress();
      if (mounted && _installingMic && value != null && value.isNotEmpty && value != _micProgress) {
        setState(() => _micProgress = value);
      }
    }) : null;
    String? error;
    try {
      error = await ORRemote.installHostMicrophone(zip: zip, repair: _micSetupIssue == 'mic-cable-partial');
    } finally {
      _micProgressPoll?.cancel();
      _micProgressPoll = null;
    }
    if (!mounted) return;
    setState(() {
      _installingMic = false;
      _micProgress = null;
      _micInstallError = error;
    });
    await _refresh();
  }

  Widget _micRow(BuildContext context) {
    final s = S.of(context);
    final issue = _micSetupIssue;
    String detail(String code) => s.micSetupError(code, windows: _isWindows);
    final repair = issue == 'mic-cable-partial';
    final setup = repair || _micNeedsDriver(issue);
    final sound = issue == 'mic-cable-disabled' || issue == 'windows-virtual-device-default-output';
    final hint = switch (issue) {
      null => s.micWindowsReady,
      'windows-virtual-device-missing' => s.micWindowsSetupHint,
      'no-virtual-device' => s.micSetupHint,
      _ => detail(issue),
    };
    return ORListRow(
      icon: Icons.mic_outlined,
      title: s.micVirtualInput,
      subtitle: _micBusy
          ? s.micSetupProgress(_micProgress, windows: _isWindows)
          : _micInstallError == null ? hint : detail(_micInstallError!),
      trailing: _micBusy
          ? _installSpinner
          : Row(mainAxisSize: MainAxisSize.min, children: [
              if (issue == null && _micInstallError == null) _grantedBadge(context, label: s.helperReady),
              if (setup)
                ORButton(
                  label: repair ? s.repair : s.install,
                  variant: ORButtonVariant.secondary,
                  size: ORButtonSize.small,
                  onPressed: () => unawaited(_installMicrophone()),
                ),
              if (_isWindows && setup)
                ORIconButton(
                  icon: Icons.folder_open_outlined,
                  tooltip: s.micImportZip,
                  size: 30,
                  onPressed: () => unawaited(_installMicrophone(local: true)),
                ),
              if (sound)
                ORButton(
                  label: s.micSoundSettings,
                  variant: ORButtonVariant.secondary,
                  size: ORButtonSize.small,
                  onPressed: () => unawaited(ORRemote.openSoundSettings()),
                ),
              if (_isWindows || !setup)
                _recheck(context, () {
                  setState(() => _micInstallError = null);
                  unawaited(_refresh());
                }),
            ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final granted = _granted;
    if (!ORRemote.supported || granted == null) return const SizedBox.shrink();
    final s = S.of(context);
    final micIssue = _micSetupIssue;
    final system = !widget.guide || !_isWindows;
    // Every row uses the same button: the badge, not the color, tells what is
    // left to do.
    Widget button(String label, VoidCallback onPressed) => ORButton(
      label: label,
      variant: ORButtonVariant.secondary,
      size: ORButtonSize.small,
      onPressed: onPressed,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.guide) ORSectionHeader(title: s.hostPermissions),
        ORListGroup(
          children: [
            if (system)
              ORListRow(
                icon: Icons.screen_share_outlined,
                title: s.screenRecording,
                subtitle: granted.screenPending
                    ? s.reopenToApplyHint
                    : s.screenRecordingHint,
                trailing: granted.screen
                    ? _grantedBadge(context)
                    : granted.screenPending
                    ? button(
                        s.reopen,
                        () => unawaited(ORRemote.relaunch()),
                      )
                    : button(
                        s.grantPermission,
                        () => unawaited(
                          ORRemote.openPermissionSettings(screen: true),
                        ),
                      ),
              ),
            if (system)
              ORListRow(
                icon: Icons.mouse_outlined,
                title: s.accessibility,
                subtitle: s.accessibilityHint,
                trailing: granted.input
                    ? _grantedBadge(context)
                    : button(
                        s.grantPermission,
                        () => unawaited(
                          ORRemote.openPermissionSettings(screen: false),
                        ),
                      ),
              ),
            if (_isMacOS)
              ORListRow(
                icon: Icons.folder_outlined,
                title: s.fullDiskAccess,
                subtitle: s.fullDiskAccessHint,
                trailing: granted.fullDisk
                    ? _grantedBadge(context)
                    : button(
                        s.grantPermission,
                        () => unawaited(
                          ORRemote.openPermissionSettings(fullDisk: true),
                        ),
                      ),
              ),
            ...serviceRows(context),
            if (_isWindows || micIssue != null || _micBusy || _micInstallError != null)
              _micRow(context),
          ],
        ),
      ],
    );
  }
}
