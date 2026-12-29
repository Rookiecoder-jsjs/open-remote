// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../chrome.dart';
import '../dialogs.dart';
import '../mock.dart';
import '../state.dart';
import '../strings.dart';
import 'device_info.dart';
import 'device_list.dart' show DeviceSyncNotice;

/// "全部设备": grouped rows with an info button and the add banner.
class AllDevicesPage extends StatelessWidget {
  const AllDevicesPage({super.key, required this.onOpen, this.onBack});
  final ValueChanged<MockDevice> onOpen;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final g = AppScope.of(context);
    Widget row(MockDevice d) => ORDeviceRow(
      name: d.name,
      platform: d.platform,
      presence: d.presence,
      tag: d.isThis
          ? s.thisDevice
          : g.lanMark(s, d.id),
      onTap: d.controllable ? () => onOpen(d) : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Builder(
            builder: (context) => ORIconButton(
              icon: ORIcons.info,
              iconSize: 18,
              tooltip: s.deviceInfo,
              onPressed: () {
                if (m.isMobileLayout) {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (infoContext) => DeviceInfoPage(
                        device: d,
                        onOpenHome: d.supportsRemoteControl
                            ? () {
                                Navigator.of(infoContext).pop();
                                onOpen(d);
                              }
                            : null,
                      ),
                    ),
                  );
                } else {
                  showDeviceInfoDialog(context, d);
                }
              },
            ),
          ),
          SizedBox(
            width: 28,
            child: d.controllable
                ? Icon(ORIcons.chevronRight, size: 14, color: c.textTertiary)
                : null,
          ),
        ],
      ),
    );
    Widget group(String title, List<MockDevice> list) => list.isEmpty && g.supportsLan ? const SizedBox.shrink() : ORCollapsibleGroup(
      title: title,
      count: list.length,
      trailingChevron: m.isMobileLayout,
      child: m.isMobileLayout
          ? ORListGroup(
              dividerIndent: 53,
              children: [for (final d in list) row(d)],
            )
          : Column(
              children: [
                for (final d in list)
                  Padding(
                    padding: const EdgeInsets.only(bottom: ORSpace.md),
                    child: ORCard(
                      padding: EdgeInsets.zero,
                      clip: true,
                      child: row(d),
                    ),
                  ),
              ],
            ),
    );

    final bar = ORTopBar(
      onBack: onBack,
      backTooltip: s.back,
      title: Text(s.allDevices, style: m.isMobileLayout ? null : t.headline),
      actions: m.isMobileLayout ? const [] : const [ToolbarActions()],
    );
    final list = ListView(
      padding: EdgeInsets.fromLTRB(
        m.pagePadding,
        m.isMobileLayout ? 0 : m.pagePadding,
        m.pagePadding,
        m.isMobileLayout ? ORSpace.xl : 80,
      ),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (g.deviceSyncFailure case final failure?) ...[
                  DeviceSyncNotice(failure: failure),
                  const SizedBox(height: ORSpace.md),
                ],
                if (g.refreshingDirectory)
                  ORLoadingState(
                    padding: const EdgeInsets.symmetric(vertical: ORSpace.lg),
                    message: s.loadingDevices,
                  ),
                if (g.loggedIn &&
                    !g.refreshingDirectory &&
                    g.showAddBanner &&
                    g.deviceSyncFailure == null) ...[
                  ORInfoBanner(
                    title: s.addOtherDevices,
                    message: s.addOtherHint,
                    icon: AppIcons.addToQueue,
                    onClose: g.dismissAddBanner,
                  ),
                  const SizedBox(height: ORSpace.xl),
                ],
                group(
                  s.computers,
                  g.devices.where((d) => !d.platform.isMobile).toList(),
                ),
                SizedBox(
                  height: g.devices.isEmpty ? 0 : m.isMobileLayout ? ORSpace.inset : ORSpace.sm,
                ),
                group(
                  s.phones,
                  g.devices.where((d) => d.platform.isMobile).toList(),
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
        appBar: bar,
        body: SafeArea(top: false, child: list),
      );
    }

    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(children: [bar, Expanded(child: list)]),
    );
  }
}
