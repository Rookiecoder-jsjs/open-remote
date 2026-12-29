// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chrome.dart';
import '../dialogs.dart';
import '../file_transfer/file_transfer_window.dart';
import '../mock.dart';
import '../host_name.dart';
import '../state.dart';
import 'device_info.dart';
import 'device_tool_actions.dart';
import 'device_tools.dart';
import 'port_mapping.dart';
import 'controlled.dart' show platformOf;
import 'quick_launch.dart';
import '../session_window.dart';
import '../strings.dart';
import '../device_actions.dart';

/// Device home: status + name, wallpaper hero card, quick launch, info.
class DeviceDetailPage extends StatefulWidget {
  const DeviceDetailPage({super.key, required MockDevice device, this.onBack}) : initial = device;

  /// The device as first opened; [build] follows later updates (rename).
  final MockDevice initial;
  final VoidCallback? onBack;

  @override
  State<DeviceDetailPage> createState() => _DeviceDetailPageState();
}

class _DeviceDetailPageState extends State<DeviceDetailPage> {
  final _orders = <bool, List<DeviceTool>>{};

  @override
  void initState() {
    super.initState();
    unawaited(_loadToolOrder());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final device = widget.initial;
      if (!device.supportsRemoteControl || !device.controllable || device.isThis) return;
      final target = remoteTargetFor(AppScope.of(context), device);
      if (target != null) unawaited(ORRemoteViewer.prepareInitial(target.server));
    });
  }

  static String _orderKey(bool phone) =>
      'device.tools.${phone ? 'phone' : 'desktop'}';

  Future<void> _loadToolOrder() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        for (final phone in [false, true]) {
          _orders.putIfAbsent(
            phone,
            () => deviceToolOrder(phone, prefs.getStringList(_orderKey(phone))),
          );
        }
      });
    } catch (_) {
      // The default tool order works without local storage.
    }
  }

  Future<void> _saveToolOrder(bool phone, List<DeviceTool> order) async {
    setState(() => _orders[phone] = order);
    try {
      if (await (await SharedPreferences.getInstance()).setStringList(
        _orderKey(phone),
        order.map((tool) => tool.name).toList(),
      )) {
        return;
      }
    } catch (_) {
      // The changed order can still be used on the current page.
    }
    if (mounted) {
      showOUToast(context, S.of(context).toolOrderSaveFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final g = AppScope.of(context);
    final initial = widget.initial;
    MockDevice? currentDevice() => g.devices.where((d) => d.id == initial.id).firstOrNull;
    final current = currentDevice();
    final device = current ?? initial;
    if (!device.supportsRemoteControl) return DeviceInfoPage(device: device);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final presence = current == null && (g.connected || g.supportsLan)
        ? ORPresence.offline
        : device.controlPresence;
    final presenceLabel = switch (presence) {
      ORPresence.online => s.online,
      ORPresence.busy => s.busy,
      ORPresence.offline => s.offline,
    };
    final blocked = g.sessionUnavailable(device);
    final enabled = presence != ORPresence.offline && device.controllable && !blocked;
    final connected = g.controlling(device);
    final local = !connected && g.localSession(device);
    final elsewhere = !connected && !local && !blocked && device.beingControlled;
    void enter({bool view = false, QuickLaunchApp? launchApp}) {
      if (!context.mounted) return;
      openRemoteSession(context, currentDevice() ?? device, view: view, launchApp: launchApp);
    }

    void launch(QuickLaunchApp app) {
      if (elsewhere) {
        showTakeOverDialog(context, device, then: () {
          if (context.mounted) enter(launchApp: app);
        });
      } else {
        enter(launchApp: app);
      }
    }

    Map<DeviceTool, VoidCallback> toolActions() {
      final target = currentDevice();
      if (target == null || target.isThis) return const {};
      if (target.presence == ORPresence.offline) {
        return {
          if (target.remote?.canWake == true && (g.localServices(target.id) || g.client.session != null) && g.client.device != null)
            DeviceTool.wake: () => runDeviceTool(context, target, DeviceTool.wake),
        };
      }
      final remote = remoteTargetFor(g, target);
      final canControl = (g.connected || g.supportsLan)
          ? remote != null && target.remote?.accepts == true && !blocked
          : AppState.demoMode;
      void connect({bool view = false}) {
        void open() {
          if (context.mounted) {
            openRemoteSession(context, currentDevice() ?? target, view: view);
          }
        }
        if (!g.controlling(target) && target.beingControlled && !g.localSession(target)) {
          showTakeOverDialog(context, target, then: open);
        } else {
          open();
        }
      }

      return {
        if (target.remote?.filesOnline == true && supportsFileTarget(remote))
          DeviceTool.files: () => openDeviceFiles(context, target),
        if (remote != null &&
            !remote.isAssist &&
            (target.platform == ORDevicePlatform.macos ||
                target.platform == ORDevicePlatform.windows ||
                target.platform == ORDevicePlatform.linux))
          DeviceTool.terminal: () => openDeviceTerminal(
            context, target, remote, onDesktop: canControl ? () => connect() : null,
          ),
        if (canControl) DeviceTool.watch: () => connect(view: true),
        if (canControl && target.remote?.tools == true) ...{
          DeviceTool.restart: () => runDeviceTool(context, target, DeviceTool.restart),
          DeviceTool.shutdown: () => runDeviceTool(context, target, DeviceTool.shutdown),
          if (ORRemote.supported && !g.localServices(target.id))
            DeviceTool.portMapping: () => showPortMapping(context, target),
        },
      };
    }

    final order = _orders[m.isPhone] ?? deviceToolOrder(m.isPhone);
    final actions = toolActions();
    Future<void> moreTools() async {
      final tool = await showDeviceTools(
        context,
        phone: m.isPhone,
        target: device.platform,
        order: order,
        available: (panel) {
          AppScope.of(panel);
          return toolActions().keys.toSet();
        },
        onOrderChanged: (updated) {
          if (mounted) unawaited(_saveToolOrder(m.isPhone, updated));
        },
      );
      if (mounted && widget.initial.id == device.id && tool != null) {
        toolActions()[tool]?.call();
      }
    }

    final moreButton = Builder(
      builder: (anchor) => ORGlassBarButton.icon(
        'ellipsis',
        ORIconButton(
          icon: ORIcons.more,
          tooltip: s.more,
          onPressed: () => showOUPopover<void>(
            anchor,
            alignRight: m.isMobileLayout,
            builder: (context) => ORMenuPanel(
              width: m.isMobileLayout ? 200 : 168,
              entries: m.isMobileLayout
                  ? [
                      ORMenuItem(
                        label: s.deviceDetails,
                        icon: ORIcons.info,
                        onTap: () {
                          Navigator.pop(context);
                          Navigator.of(anchor).push(
                            MaterialPageRoute<void>(
                              builder: (_) => DeviceInfoPage(device: device),
                            ),
                          );
                        },
                      ),
                    ]
                  : [
                      ORMenuItem(
                        label: s.refresh,
                        icon: AppIcons.refresh,
                        onTap: () {
                          Navigator.pop(context);
                          g.refreshDevices();
                        },
                      ),
                      ORMenuItem(
                        label: s.rename,
                        icon: AppIcons.edit,
                        onTap: () {
                          Navigator.pop(context);
                          showRenameDeviceDialog(anchor, device);
                        },
                      ),
                      ORMenuItem(
                        label: s.deviceInfo,
                        icon: AppIcons.info,
                        onTap: () {
                          Navigator.pop(context);
                          showDeviceInfoDialog(anchor, device);
                        },
                      ),
                      const ORMenuDivider(),
                      ORMenuItem(
                        label: s.deleteDevice,
                        icon: AppIcons.delete,
                        destructive: true,
                        onTap: () {
                          Navigator.pop(context);
                          showDeleteDeviceDialog(anchor, device);
                        },
                      ),
                    ],
            ),
          ),
        ),
      ),
    );

    final header = Row(
      children: [
        ORStatusPill(label: presenceLabel, presence: presence),
        const SizedBox(width: ORSpace.md),
        (m.isMobileLayout ? Expanded.new : Flexible.new)(
          child: Text(
            device.name,
            overflow: TextOverflow.ellipsis,
            style: t.title,
          ),
        ),
        if (device.isThis) ...[
          const SizedBox(width: ORSpace.sm),
          ORTag(label: s.thisDevice, accent: true),
        ],
        SizedBox(width: m.isMobileLayout ? ORSpace.sm : ORSpace.xs),
        if (!m.isMobileLayout) moreButton,
      ],
    );

    final list = ListView(
      padding: EdgeInsets.fromLTRB(
        m.pagePadding,
        m.isMobileLayout ? ORSpace.sm : m.pagePadding,
        m.pagePadding,
        m.isMobileLayout ? ORSpace.xl : 120,
      ),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: m.isMobileLayout ? 860 : 980),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (local || blocked) ...[
                  ORInfoBanner(
                    title: s.controlledStatus,
                    icon: AppIcons.desktop,
                    message: blocked
                        ? (local ? s.lanOccupied : s.accountOccupied)
                        : s.lanReplace,
                  ),
                  const SizedBox(height: ORSpace.lg),
                ] else if (connected || elsewhere) ...[
                  // Folds open to the sessions controlling this device.
                  ORControlledStatusCard(
                    title: s.controllingTitle,
                    message: connected ? s.controllingMsg : s.controlledByAccount(1),
                    sectionTitle: connected && g.useLan(device.id) ? s.lanInUse : s.accountDevices,
                    initiallyExpanded: false,
                    action: m.isPhone
                        ? null
                        : ORButton(
                            label: s.disconnectAllRemote,
                            variant: ORButtonVariant.secondary,
                            size: ORButtonSize.small,
                            onPressed: () => showDisconnectDialog(context, device),
                          ),
                    children: [
                      if (elsewhere)
                        ORControllerRow(
                          name: device.remote?.controllerName ?? s.unknownDevice,
                          platform: platformOf(device.remote?.controllerPlatform ?? ''),
                          mode: s.remoteControl,
                          durationLabel: s.connectionTime,
                          since: g.sessionSince(device),
                          disconnectLabel: s.disconnectRemote,
                          onDisconnect: () => showDisconnectDialog(context, device),
                        )
                      else
                        ORControllerRow(
                          name: g.client.device?.name ?? localDeviceName(),
                          platform: platformOf(localPlatform()),
                          mode: s.remoteControl,
                          durationLabel: s.connectionTime,
                          since: g.controllingSince,
                          disconnectLabel: s.disconnectRemote,
                          onDisconnect: () => showDisconnectDialog(context, device),
                        ),
                    ],
                  ),
                  const SizedBox(height: ORSpace.xl),
                ],
                ORDeviceHeroCard(
                  connected: connected
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const ORRemoteScreenIcon(size: 72, color: Colors.white),
                            const SizedBox(height: ORSpace.md),
                            Text(s.connectedLabel, style: t.headline.copyWith(color: Colors.white)),
                            const SizedBox(height: ORSpace.lg),
                            ORButton(
                              label: s.showRemoteWindow,
                              onPressed: () => openRemoteSession(context, device),
                            ),
                          ],
                        )
                      : null,
                  enterLabel: s.enterDesktop,
                  enterIdentifier: enabled ? 'or-enter-${device.id}' : null,
                  onEnter: enabled
                      ? () => elsewhere ? showTakeOverDialog(context, device, then: enter) : enter()
                      : null,
                  enabled: enabled || device.isThis,
                  wallpaperSeed: device.seed,
                  expectsWallpaper: g.expectsWallpaper(device),
                  wallpaper: switch (g.wallpaperOf(device)) {
                    final b? => MemoryImage(b),
                    null => null,
                  },
                  actions: [
                    for (final tool in order.take(m.isPhone ? 3 : 4))
                      ORAction(
                        icon: tool.icon,
                        label: tool.label(s, device.platform),
                        onTap: actions[tool],
                      ),
                    ORAction(
                      icon: ORDeviceCenterIcons.gridView,
                      label: s.moreTools,
                      iconOnly: !m.isPhone,
                      onTap: moreTools,
                    ),
                  ],
                ),
                if (device.platform == ORDevicePlatform.macos ||
                    device.platform == ORDevicePlatform.windows)
                  DeviceQuickLaunch(
                    key: ValueKey((device.id, g.localServices(device.id))),
                    state: g,
                    device: device,
                    canLaunch: enabled &&
                        (device.remote?.accepts ?? true) &&
                        (AppState.demoMode ||
                            remoteTargetFor(g, device) != null),
                    onLaunch: launch,
                  ),
              ],
            ),
          ),
        ),
      ],
    );

    if (m.isMobileLayout) {
      return Scaffold(
        backgroundColor: c.background,
        appBar: ORTopBar(
          onBack: widget.onBack,
          backTooltip: s.back,
          centerTitle: false,
          title: header,
          actions: [moreButton],
        ),
        body: SafeArea(top: false, child: list),
      );
    }

    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(
        children: [
          ORTopBar(
            onBack: widget.onBack,
            backTooltip: s.back,
            title: header,
            actions: const [ToolbarActions()],
          ),
          Expanded(child: list),
        ],
      ),
    );
  }
}

/// "断开远控": ends the session [device] is in — this device's (closing its
/// window) or another one's.
Future<void> showDisconnectDialog(BuildContext context, MockDevice device) async {
  final g = AppScope.of(context);
  final mine = g.controlling(device);
  String? error;
  var busy = false;
  await showOUDialog<void>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        final s = S.of(context);
        Future<void> disconnect() async {
          if (busy) return;
          setState(() => busy = true);
          try {
            if (mine) await closeRemoteSession(g, device.id);
            await g.disconnectDevice(device);
            if (context.mounted) Navigator.pop(context);
          } on ORClientFailure catch (e) {
            setState(() {
              busy = false;
              error = s.reason(e.message) ?? s.operationFailed;
            });
          }
        }

        return ORDialog(
          title: s.disconnectConfirm,
          showClose: false,
          width: 400,
          closeTooltip: s.cancel,
          actions: [
            ORButton(label: s.cancel, variant: ORButtonVariant.secondary, onPressed: () => Navigator.pop(context)),
            ORButton(label: s.disconnectRemote, variant: ORButtonVariant.danger, onPressed: busy ? null : disconnect),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(s.disconnectConfirmHint(device.name), style: context.or.text.label),
              if (error != null) ...[
                const SizedBox(height: ORSpace.md),
                Text(error!, style: context.or.text.caption.copyWith(color: context.or.colors.danger)),
              ],
            ],
          ),
        );
      },
    ),
  );
}

/// "接管当前设备": another device on the account is controlling [device].
/// Confirming requests takeover. [then] starts the join that asks the host.
Future<void> showTakeOverDialog(BuildContext context, MockDevice device, {required VoidCallback? then}) async {
  final g = AppScope.of(context);
  String? error;
  var busy = false;
  final done = await showOUDialog<bool>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        final s = S.of(context);
        Future<void> takeOver() async {
          if (busy) return;
          setState(() {
            busy = true;
            error = null;
          });
          try {
            await g.takeOver(device);
            if (context.mounted) Navigator.pop(context, true);
          } on ORClientFailure catch (e) {
            if (!context.mounted) return;
            setState(() {
              busy = false;
              error = e.code == 'http_404'
                  ? s.takeOverUpdateServer
                  : s.reason(e.message) ?? s.operationFailed;
            });
          }
        }

        return ORDialog(
          title: s.takeOverTitle,
          showClose: false,
          icon: AppIcons.priorityHigh,
          width: 400,
          closeTooltip: s.cancel,
          actions: [
            ORButton(
              label: s.cancel,
              variant: ORButtonVariant.secondary,
              onPressed: () => Navigator.pop(context, false),
            ),
            ORButton(label: s.takeOver, onPressed: busy ? null : takeOver),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(s.takeOverHint, style: context.or.text.label),
              if (error != null) ...[
                const SizedBox(height: ORSpace.md),
                Text(error!, style: context.or.text.caption.copyWith(color: context.or.colors.danger)),
              ],
            ],
          ),
        );
      },
    ),
  );
  if (done == true && context.mounted) then?.call();
}
