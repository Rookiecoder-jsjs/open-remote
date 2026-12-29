// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'color_diagnostics.dart';
import 'color_hardware_matrix.dart';
import 'remote_models.dart';
import 'session_hint.dart';

bool _isZh(BuildContext context) =>
    Localizations.localeOf(context).languageCode.toLowerCase().startsWith('zh');

/// Snapshot passed to the unified "编解码与显示能力" dialog/page.
@immutable
class VideoCapabilitiesViewData {
  const VideoCapabilitiesViewData({
    this.activeCodec,
    this.codecOptions = const {},
    this.softwareCodecs = const {},
    this.viewer,
    this.host,
    this.encoder,
    this.decoder,
    this.runtimeError,
    this.initialFocus = VideoCapability.hevcHdr,
    this.localOnly = false,
    this.loading = false,
  });

  factory VideoCapabilitiesViewData.fromStats(
    RemoteStats stats, {
    VideoCapability? initialFocus,
    String? runtimeError,
  }) => VideoCapabilitiesViewData(
    activeCodec: stats.codec,
    codecOptions: stats.codecOptions,
    softwareCodecs: stats.softwareCodecs,
    viewer: stats.viewerColorDiagnostics,
    host: stats.hostColorDiagnostics,
    encoder: stats.encoder,
    decoder: stats.decoder,
    runtimeError: runtimeError,
    initialFocus:
        initialFocus ??
        (stats.codec != null && stats.codec != 'h264'
            ? VideoCapability.fromCodec(stats.codec!)
            : VideoCapability.hevcHdr),
  );

  factory VideoCapabilitiesViewData.fromAttribution(ColorAttribution attr) =>
      VideoCapabilitiesViewData(
        viewer: attr.viewer,
        host: attr.host,
        runtimeError: attr.runtimeError,
        initialFocus: attr.feature == ColorFeature.hevcHdr
            ? VideoCapability.hevcHdr
            : VideoCapability.hevc444,
      );

  final String? activeCodec;
  final Map<String, bool> codecOptions;
  final Set<String> softwareCodecs;
  final ColorDiagnostics? viewer;
  final ColorDiagnostics? host;
  final String? encoder;
  final String? decoder;
  final String? runtimeError;
  final VideoCapability initialFocus;
  final bool localOnly;
  final bool loading;
}

/// Probes this device's local viewer (decode) and, on desktops, host (encode)
/// hardware capabilities for the Settings self-check view.
Future<VideoCapabilitiesViewData> probeLocalVideoCapabilities({
  bool? softwareDecode,
}) async {
  final raw = await ORRemote.localColorDiagnostics(
    softwareDecode: softwareDecode,
  );
  return VideoCapabilitiesViewData(
    viewer: ColorDiagnostics.fromJson(raw.viewer),
    host: ColorDiagnostics.fromJson(raw.host),
    localOnly: true,
    initialFocus: VideoCapability.hevcHdr,
  );
}

/// Shows a light toast/hint (used when a clickable codec/colour action fails at
/// runtime), with a clickable `!` button that opens the unified detail dialog
/// or portrait page.
VoidCallback? showColorUnavailableFeedback(
  BuildContext context, {
  required ColorAttribution attribution,
  required bool usePage,
  RemoteStats? stats,
  String? overrideText,
  SessionHintKind kind = SessionHintKind.info,
  VoidCallback? onOpenDetails,
}) {
  final zh = _isZh(context);
  final text = overrideText ?? shortAttributionHint(attribution, zh: zh);
  final data = stats != null
      ? VideoCapabilitiesViewData.fromStats(
          stats,
          initialFocus: attribution.feature == ColorFeature.hevcHdr
              ? VideoCapability.hevcHdr
              : VideoCapability.hevc444,
          runtimeError: attribution.runtimeError,
        )
      : VideoCapabilitiesViewData.fromAttribution(attribution);
  return showSessionHint(
    context,
    text,
    kind: kind,
    detailsTooltip: zh ? '查看编解码与显示能力' : 'View codec & display capabilities',
    hold: const Duration(seconds: 5),
    onDetails: () {
      if (!context.mounted) return;
      if (onOpenDetails != null) {
        onOpenDetails();
      } else if (usePage) {
        openVideoCapabilitiesPage(context, data: data);
      } else {
        showVideoCapabilitiesDialog(context, data: data);
      }
    },
  );
}

/// Shows a runtime error toast for any video codec switch failure with a `!`
/// button that jumps straight to the unified capabilities detail view.
VoidCallback? showVideoCodecErrorFeedback(
  BuildContext context, {
  required String message,
  required RemoteStats stats,
  required bool usePage,
  VideoCapability initialFocus = VideoCapability.h265,
  VoidCallback? onOpenDetails,
}) {
  final zh = _isZh(context);
  final data = VideoCapabilitiesViewData.fromStats(
    stats,
    initialFocus: initialFocus,
    runtimeError: message,
  );
  return showSessionHint(
    context,
    message,
    kind: SessionHintKind.error,
    detailsTooltip: zh ? '查看编解码与显示能力' : 'View codec & display capabilities',
    hold: const Duration(seconds: 5),
    onDetails: () {
      if (!context.mounted) return;
      if (onOpenDetails != null) {
        onOpenDetails();
      } else if (usePage) {
        openVideoCapabilitiesPage(context, data: data);
      } else {
        showVideoCapabilitiesDialog(context, data: data);
      }
    },
  );
}

/// Desktop modal dialog: single column with the 5-row capability chain
/// (remote screen → remote encode → local decode → local screen); the hardware
/// support table is pushed in place from a link row.
Future<void> showVideoCapabilitiesDialog(
  BuildContext context, {
  required VideoCapabilitiesViewData data,
  Future<VideoCapabilitiesViewData> Function()? probe,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) =>
        _DesktopCapabilitiesDialog(data: data, probe: probe),
  );
}

/// Opens the desktop modal dialog in Settings local self-check mode, probing
/// this device's real hardware decode & encode capabilities asynchronously.
Future<void> showLocalVideoCapabilitiesDialog(
  BuildContext context, {
  Future<VideoCapabilitiesViewData> Function()? probe,
  bool? softwareDecode,
}) => showVideoCapabilitiesDialog(
  context,
  data: const VideoCapabilitiesViewData(localOnly: true, loading: true),
  probe: probe ??
      () => probeLocalVideoCapabilities(softwareDecode: softwareDecode),
);

/// Mobile portrait page with the same capability chain; the hardware support
/// table is a separate pushed page.
Future<void> openVideoCapabilitiesPage(
  BuildContext context, {
  required VideoCapabilitiesViewData data,
  Future<VideoCapabilitiesViewData> Function()? probe,
}) {
  return Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute<void>(
      builder: (pageContext) =>
          _MobileCapabilitiesPage(data: data, probe: probe),
    ),
  );
}

/// Opens the mobile portrait page in Settings local self-check mode.
Future<void> openLocalVideoCapabilitiesPage(
  BuildContext context, {
  Future<VideoCapabilitiesViewData> Function()? probe,
  bool? softwareDecode,
}) => openVideoCapabilitiesPage(
  context,
  data: const VideoCapabilitiesViewData(localOnly: true, loading: true),
  probe: probe ??
      () => probeLocalVideoCapabilities(softwareDecode: softwareDecode),
);

/// Compatibility wrappers preserving direct callers and tests.
Future<void> showColorSupportDialog(
  BuildContext context, {
  required ColorAttribution attribution,
}) => showVideoCapabilitiesDialog(
  context,
  data: VideoCapabilitiesViewData.fromAttribution(attribution),
);

Future<void> openColorSupportPage(
  BuildContext context, {
  required ColorAttribution attribution,
}) => openVideoCapabilitiesPage(
  context,
  data: VideoCapabilitiesViewData.fromAttribution(attribution),
);

// ============================================================================
// Layout constants
// ============================================================================

const double _kNodeCell = 72; // desktop chain node cell
const double _kArrow = 18;
const double _kVerdict = 104;
const double _kNodeCellCompact = 34; // phone / narrow chain node cell
const double _kMatrixCell = 58;
const double _kMatrixCellCompact = 46;

bool get _canOpenDisplaySettings =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS);

Future<void> _openDisplaySettings() async {
  final uri = switch (defaultTargetPlatform) {
    TargetPlatform.windows => Uri.parse('ms-settings:display'),
    TargetPlatform.macOS => Uri.parse(
      'x-apple.systempreferences:com.apple.Displays-Settings.extension',
    ),
    _ => null,
  };
  if (uri == null) return;
  try {
    await launchUrl(uri);
  } catch (_) {}
}

typedef _PinnedEntry = ({String label, HardwareSupportEntry entry});

/// Chips detected on each end, matched to catalog rows for pinning.
List<_PinnedEntry> _pinnedEntries(VideoCapabilitiesViewData data, bool zh) {
  final out = <_PinnedEntry>[];
  void add(String label, ColorDiagnostics? d) {
    if (d == null || d.env.chip.isEmpty) return;
    final e = matchHardwareEntry(d.env.chip, os: d.env.os);
    if (e == null || out.any((p) => p.entry.id == e.id)) return;
    out.add((label: label, entry: e));
  }

  if (data.localOnly) {
    add(zh ? '本机' : 'This device', data.viewer ?? data.host);
  } else {
    add(zh ? '本机' : 'Local', data.viewer);
    add(zh ? '远端' : 'Remote', data.host);
  }
  return out;
}

List<HardwareVendor> _vendorsFor(HardwareCategory cat) => switch (cat) {
  HardwareCategory.desktop => const [
    HardwareVendor.nvidia,
    HardwareVendor.amd,
    HardwareVendor.intel,
    HardwareVendor.appleMac,
    HardwareVendor.qualcommPc,
  ],
  HardwareCategory.mobile => const [
    HardwareVendor.appleMobile,
    HardwareVendor.qualcomm,
    HardwareVendor.mediatek,
    HardwareVendor.huawei,
    HardwareVendor.samsung,
    HardwareVendor.google,
    HardwareVendor.xiaomi,
  ],
};

List<HardwareSupportEntry> _filterEntries({
  required HardwareCategory category,
  required String query,
}) {
  final q = query.trim().toLowerCase();
  return colorHardwareMatrix.where((e) {
    if (q.isEmpty) return e.category == category;
    final hay = [
      e.vendor.zh,
      e.vendor.en,
      e.generationZh,
      e.generationEn,
      e.shortModelsZh,
      e.shortModelsEn,
      e.models,
      e.noteZh,
      e.noteEn,
    ].join(' ').toLowerCase();
    // A search spans both categories so "6500 XT" or "玄戒" always hits.
    return hay.contains(q);
  }).toList();
}

String _statusLabel(SupportStatus status, bool zh) => switch (status) {
  SupportStatus.yes => zh ? '支持' : 'Yes',
  SupportStatus.partial => zh ? '部分型号' : 'Some models',
  SupportStatus.unknown => zh ? '需实测' : 'Probed',
  SupportStatus.no => zh ? '不支持' : 'No',
};

// ============================================================================
// Shared probe handling (Settings self-check refresh)
// ============================================================================

mixin _CapabilitiesProbe<W extends StatefulWidget> on State<W> {
  late VideoCapabilitiesViewData data;
  Future<VideoCapabilitiesViewData> Function()? get probe;

  void initProbe(VideoCapabilitiesViewData initial) {
    data = initial;
    if (probe != null) unawaited(runProbe());
  }

  Future<void> runProbe() async {
    final fn = probe;
    if (fn == null) return;
    VideoCapabilitiesViewData blank({required bool loading}) =>
        VideoCapabilitiesViewData(
          viewer: data.viewer,
          host: data.host,
          localOnly: true,
          loading: loading,
          initialFocus: data.initialFocus,
        );
    if (!data.loading) setState(() => data = blank(loading: true));
    try {
      final result = await fn();
      if (!mounted) return;
      setState(() => data = result);
    } catch (_) {
      if (!mounted) return;
      setState(() => data = blank(loading: false));
    }
  }
}

// ============================================================================
// Desktop: single-column dialog, hardware table pushed in place
// ============================================================================

class _DesktopCapabilitiesDialog extends StatefulWidget {
  const _DesktopCapabilitiesDialog({required this.data, this.probe});

  final VideoCapabilitiesViewData data;
  final Future<VideoCapabilitiesViewData> Function()? probe;

  @override
  State<_DesktopCapabilitiesDialog> createState() =>
      _DesktopCapabilitiesDialogState();
}

class _DesktopCapabilitiesDialogState extends State<_DesktopCapabilitiesDialog>
    with _CapabilitiesProbe {
  bool _showCatalog = false;
  bool _techOpen = false;
  final Set<VideoCapability> _expandedRows = <VideoCapability>{};
  final _catalog = _CatalogState(HardwareCategory.desktop);

  @override
  Future<VideoCapabilitiesViewData> Function()? get probe => widget.probe;

  @override
  void initState() {
    super.initState();
    initProbe(widget.data);
    final local = widget.data.viewer ?? widget.data.host;
    if (local != null && _isMobileOsName(local.env.os)) {
      _catalog.category = HardwareCategory.mobile;
    }
  }

  @override
  void dispose() {
    _catalog.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;

    return Dialog(
      backgroundColor: c.background,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ORRadius.lg),
        side: BorderSide(color: c.border, width: 0.75),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580, maxHeight: 640),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              color: c.surface,
              padding: EdgeInsets.fromLTRB(_showCatalog ? 8 : 20, 9, 12, 9),
              child: Row(
                children: [
                  if (_showCatalog) ...[
                    ORIconButton(
                      icon: AppIcons.chevronLeft,
                      tooltip: zh ? '返回' : 'Back',
                      onPressed: () => setState(() => _showCatalog = false),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      _showCatalog
                          ? (zh ? '硬件支持表' : 'Hardware support')
                          : (zh ? '编解码与显示能力' : 'Codec & Display Capabilities'),
                      style: t.headline,
                    ),
                  ),
                  ORIconButton(
                    icon: AppIcons.close,
                    tooltip: zh ? '关闭' : 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const ORDivider(),
            Flexible(
              child: _showCatalog
                  ? _HardwareMatrixPane(
                      state: _catalog,
                      pinned: _pinnedEntries(data, zh),
                      compact: false,
                      onChanged: () => setState(() {}),
                    )
                  : LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                        child: _OverviewBody(
                          data: data,
                          compact: constraints.maxWidth < 500,
                          expandedRows: _expandedRows,
                          onToggleRow: (cap) => setState(() {
                            if (!_expandedRows.remove(cap)) _expandedRows.add(cap);
                          }),
                          techOpen: _techOpen,
                          onToggleTech: () => setState(() => _techOpen = !_techOpen),
                          onOpenCatalog: () => setState(() => _showCatalog = true),
                          onRefresh: widget.probe != null ? runProbe : null,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "NVIDIA GeForce RTX 4070 Laptop GPU" → "RTX 4070 Laptop" so device names
/// fit the column header; the full name stays in the probe details.
String _shortChipName(String chip) {
  var s = chip
      .replaceAll(RegExp(r'\((R|TM|tm|r)\)'), '')
      .replaceAll(RegExp(r'^(NVIDIA\s+GeForce|NVIDIA|AMD|Intel)\s+', caseSensitive: false), '')
      .replaceAll(RegExp(r'\s+(GPU|Graphics)$', caseSensitive: false), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (s.isEmpty) s = chip;
  return s;
}

bool _isMobileOsName(String os) {
  final o = os.toLowerCase();
  return o.contains('ios') || o.contains('android');
}

// ============================================================================
// Mobile: overview page + pushed hardware table page
// ============================================================================

class _MobileCapabilitiesPage extends StatefulWidget {
  const _MobileCapabilitiesPage({required this.data, this.probe});

  final VideoCapabilitiesViewData data;
  final Future<VideoCapabilitiesViewData> Function()? probe;

  @override
  State<_MobileCapabilitiesPage> createState() =>
      _MobileCapabilitiesPageState();
}

class _MobileCapabilitiesPageState extends State<_MobileCapabilitiesPage>
    with _CapabilitiesProbe {
  bool _techOpen = false;
  final Set<VideoCapability> _expandedRows = <VideoCapability>{};

  @override
  Future<VideoCapabilitiesViewData> Function()? get probe => widget.probe;

  @override
  void initState() {
    super.initState();
    initProbe(widget.data);
  }

  void _openCatalog() {
    final zh = _isZh(context);
    final pinned = _pinnedEntries(data, zh);
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _MobileHardwarePage(pinned: pinned),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        surfaceTintColor: Colors.transparent,
        foregroundColor: c.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: true,
        title: Text(
          zh ? '编解码与显示能力' : 'Codec & Display',
          style: t.headline,
        ),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            _OverviewBody(
              data: data,
              compact: true,
              expandedRows: _expandedRows,
              onToggleRow: (cap) => setState(() {
                if (!_expandedRows.remove(cap)) _expandedRows.add(cap);
              }),
              techOpen: _techOpen,
              onToggleTech: () => setState(() => _techOpen = !_techOpen),
              onOpenCatalog: _openCatalog,
              onRefresh: widget.probe != null ? runProbe : null,
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileHardwarePage extends StatefulWidget {
  const _MobileHardwarePage({required this.pinned});

  final List<_PinnedEntry> pinned;

  @override
  State<_MobileHardwarePage> createState() => _MobileHardwarePageState();
}

class _MobileHardwarePageState extends State<_MobileHardwarePage> {
  final _catalog = _CatalogState(HardwareCategory.mobile);

  @override
  void dispose() {
    _catalog.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        surfaceTintColor: Colors.transparent,
        foregroundColor: c.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: true,
        title: Text(zh ? '硬件支持表' : 'Hardware support', style: t.headline),
      ),
      body: SafeArea(
        top: false,
        child: _HardwareMatrixPane(
          state: _catalog,
          pinned: widget.pinned,
          compact: true,
          onChanged: () => setState(() {}),
        ),
      ),
    );
  }
}

// ============================================================================
// Overview: device header + 5 chain rows + hardware entry + probe details
// ============================================================================

class _OverviewBody extends StatelessWidget {
  const _OverviewBody({
    required this.data,
    required this.compact,
    required this.expandedRows,
    required this.onToggleRow,
    required this.techOpen,
    required this.onToggleTech,
    required this.onOpenCatalog,
    this.onRefresh,
  });

  final VideoCapabilitiesViewData data;
  final bool compact;
  final Set<VideoCapability> expandedRows;
  final ValueChanged<VideoCapability> onToggleRow;
  final bool techOpen;
  final VoidCallback onToggleTech;
  final VoidCallback onOpenCatalog;
  final VoidCallback? onRefresh;

  bool get _showHost => !data.localOnly || data.host != null;

  String _deviceName(ColorDiagnostics? d, {required bool isHost, required bool zh}) {
    if (d == null) {
      if (data.loading) return zh ? '正在检测…' : 'Probing…';
      if (isHost && !data.localOnly) return zh ? '未上报' : 'Not reported';
      return zh ? '未获取' : 'Unavailable';
    }
    if (d.env.chip.isNotEmpty) return _shortChipName(d.env.chip);
    if (d.env.os.isNotEmpty) return d.env.os;
    return zh ? '未知设备' : 'Unknown device';
  }

  String _deviceSub(ColorDiagnostics? d, {required bool zh}) {
    if (d == null) return '';
    final hdr = switch (d.env.displayHdrState) {
      'enabled' => zh ? 'HDR 开' : 'HDR on',
      'disabled' => zh ? 'HDR 关' : 'HDR off',
      'unsupported' => 'SDR',
      'virtual_unsupported' => zh ? '虚拟屏 SDR' : 'Virtual SDR',
      'headless' => zh ? '无显示器' : 'Headless',
      _ => '',
    };
    return [if (d.env.osVersion.isNotEmpty) d.env.osVersion, if (hdr.isNotEmpty) hdr]
        .join(' · ');
  }

  List<({String label, String value})> _techLines() {
    final lines = <({String label, String value})>[];
    String formatSide(ColorDiagnostics? d, String? liveCodec) {
      final parts = <String>[];
      if (liveCodec != null && liveCodec.isNotEmpty) parts.add(liveCodec);
      if (d != null) {
        if (d.env.chip.isNotEmpty) parts.add(d.env.chip);
        if (d.env.driverVersion.isNotEmpty) parts.add('driver=${d.env.driverVersion}');
        if (d.env.displayHdrDetail.isNotEmpty) parts.add(d.env.displayHdrDetail);
        for (final (name, cap) in [
          ('hdr', d.hevcHdr),
          ('444', d.hevc444),
          ('av1', d.av1),
        ]) {
          if (cap != null && !cap.supported && cap.reason.isNotEmpty) {
            parts.add('$name=${cap.reason}');
          }
        }
      }
      return parts.join(' · ');
    }

    final local = formatSide(data.viewer, data.decoder);
    final remote = formatSide(data.host, data.encoder);
    final err = data.runtimeError?.trim() ?? '';
    if (local.isNotEmpty) {
      lines.add((label: data.localOnly ? 'Decode' : 'Local', value: local));
    }
    if (remote.isNotEmpty) {
      lines.add((label: data.localOnly ? 'Encode' : 'Remote', value: remote));
    }
    if (err.isNotEmpty) lines.add((label: 'Error', value: err));
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final radius = compact ? ORRadius.lg : ORRadius.md;
    final rows = buildCapabilityChainRows(
      activeCodec: data.activeCodec,
      codecOptions: data.codecOptions,
      softwareCodecs: data.softwareCodecs,
      viewer: data.viewer,
      host: data.host,
      zh: zh,
      localOnly: data.localOnly,
    );
    final runtimeErr = data.runtimeError?.trim() ?? '';
    final techLines = _techLines();
    final localProbeEmpty =
        data.localOnly && !data.loading && data.viewer == null && data.host == null;
    final hostLabel = data.localOnly ? (zh ? '作被控' : 'As host') : (zh ? '远端 · 被控' : 'Remote · Host');
    final viewerLabel = data.localOnly ? (zh ? '作主控' : 'As viewer') : (zh ? '本机 · 主控' : 'Local · Viewer');

    Widget table;
    if (data.loading) {
      table = ORCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 22),
        radius: radius,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 1.8, color: c.textSecondary),
            ),
            const SizedBox(width: 10),
            Text(
              zh ? '正在检测本机编解码与显示能力…' : 'Probing local codec & display support…',
              style: t.caption.copyWith(color: c.textSecondary),
            ),
          ],
        ),
      );
    } else if (localProbeEmpty) {
      table = ORCard(
        padding: const EdgeInsets.all(14),
        radius: radius,
        child: Text(
          zh
              ? '当前平台暂未提供本机自动探测，可在硬件支持表中查看各芯片边界。'
              : 'Local probing is unavailable on this platform. Browse the hardware table instead.',
          style: t.caption.copyWith(color: c.textSecondary, height: 1.45),
        ),
      );
    } else {
      table = ORCard(
        padding: EdgeInsets.zero,
        clip: true,
        radius: radius,
        child: Column(
          children: [
            _ChainHeader(
              compact: compact,
              showHost: _showHost,
              localOnly: data.localOnly,
            ),
            const ORDivider(),
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) const ORDivider(indent: 14),
              _ChainRow(
                row: rows[i],
                compact: compact,
                showHost: _showHost,
                expanded: expandedRows.contains(rows[i].capability),
                onTap: rows[i].expandable ? () => onToggleRow(rows[i].capability) : null,
              ),
            ],
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (runtimeErr.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: c.danger.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(radius),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.warning_amber_rounded, size: 16, color: c.danger),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    runtimeErr,
                    style: t.caption.copyWith(
                      color: c.textPrimary,
                      fontWeight: FontWeight.w500,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        _DeviceHeader(
          data: data,
          compact: compact,
          showHost: _showHost,
          hostLabel: hostLabel,
          viewerLabel: viewerLabel,
          hostName: _deviceName(data.host, isHost: true, zh: zh),
          hostSub: _deviceSub(data.host, zh: zh),
          viewerName: _deviceName(data.localOnly ? (data.viewer ?? data.host) : data.viewer, isHost: false, zh: zh),
          viewerSub: _deviceSub(data.localOnly ? (data.viewer ?? data.host) : data.viewer, zh: zh),
          onRefresh: onRefresh != null && !data.loading ? onRefresh : null,
        ),
        SizedBox(height: compact ? 10 : 8),
        table,
        if (!data.loading && !localProbeEmpty) ...[
          const SizedBox(height: 8),
          const _ChainLegend(),
        ],
        const SizedBox(height: 14),
        ORCard(
          onTap: onOpenCatalog,
          radius: radius,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Text(zh ? '硬件支持表' : 'Hardware support table', style: t.bodyStrong.copyWith(fontSize: 13.5)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  zh
                      ? '${colorHardwareMatrix.length} 款桌面与移动芯片'
                      : '${colorHardwareMatrix.length} desktop & mobile chips',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.caption.copyWith(color: c.textTertiary),
                ),
              ),
              Icon(AppIcons.chevronRight, size: 18, color: c.textTertiary),
            ],
          ),
        ),
        if (techLines.isNotEmpty) ...[
          const SizedBox(height: 10),
          ORPressable(
            onTap: onToggleTech,
            builder: (context, s) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      zh ? '探测详情' : 'Probe details',
                      style: t.caption.copyWith(
                        color: s.hovered ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                  ),
                  AnimatedRotation(
                    duration: ORMotion.fast,
                    turns: techOpen ? 0.5 : 0,
                    child: Icon(AppIcons.chevronDown, size: 16, color: c.textTertiary),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: ORMotion.normal,
            curve: ORMotion.standard,
            alignment: Alignment.topCenter,
            child: techOpen
                ? Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(11),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(ORRadius.md),
                        border: Border.all(color: c.border, width: 0.6),
                      ),
                      child: SelectableText.rich(
                        TextSpan(
                          children: [
                            for (var i = 0; i < techLines.length; i++) ...[
                              if (i > 0) const TextSpan(text: '\n'),
                              TextSpan(
                                text: '${techLines[i].label}: ',
                                style: t.mono.copyWith(color: c.textPrimary, fontWeight: FontWeight.w600),
                              ),
                              TextSpan(
                                text: techLines[i].value,
                                style: t.mono.copyWith(color: c.textSecondary),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ],
    );
  }
}

/// Device names double as the column headers: remote on the left, local on
/// the right, following the direction the picture travels.
class _DeviceHeader extends StatelessWidget {
  const _DeviceHeader({
    required this.data,
    required this.compact,
    required this.showHost,
    required this.hostLabel,
    required this.viewerLabel,
    required this.hostName,
    required this.hostSub,
    required this.viewerName,
    required this.viewerSub,
    this.onRefresh,
  });

  final VideoCapabilitiesViewData data;
  final bool compact;
  final bool showHost;
  final String hostLabel;
  final String viewerLabel;
  final String hostName;
  final String hostSub;
  final String viewerName;
  final String viewerSub;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;

    Widget refresh() => ORIconButton(
      icon: Icons.refresh_rounded,
      tooltip: zh ? '重新检测' : 'Re-check',
      size: 26,
      iconSize: 15,
      onPressed: onRefresh,
    );

    Widget block(String role, String name, String sub, CrossAxisAlignment align) => Column(
      crossAxisAlignment: align,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(role, style: t.caption.copyWith(fontSize: 11, color: c.textTertiary)),
        const SizedBox(height: 1),
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align == CrossAxisAlignment.end
              ? TextAlign.right
              : align == CrossAxisAlignment.center
                  ? TextAlign.center
                  : TextAlign.left,
          style: t.bodyStrong.copyWith(fontSize: 13),
        ),
        if (sub.isNotEmpty)
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.caption.copyWith(fontSize: 11, color: c.textSecondary),
          ),
      ],
    );

    // Settings self-check: a single device line ("本机 · chip · OS"), plus
    // role labels over the node columns on desktop.
    if (data.localOnly) {
      final line = Container(
        padding: EdgeInsets.fromLTRB(14, 10, onRefresh != null ? 6 : 14, 10),
        decoration: BoxDecoration(
          color: c.surfaceMuted,
          borderRadius: BorderRadius.circular(compact ? ORRadius.lg : ORRadius.md),
        ),
        child: Row(
          children: [
            Text(zh ? '本机' : 'This device', style: t.caption.copyWith(color: c.textTertiary)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                [viewerName, if (viewerSub.isNotEmpty) viewerSub].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.caption.copyWith(color: c.textPrimary, fontWeight: FontWeight.w500),
              ),
            ),
            if (onRefresh != null) refresh(),
          ],
        ),
      );
      if (compact || !showHost) return line;
      final roleStyle = t.caption.copyWith(fontSize: 11, color: c.textTertiary);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          line,
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              children: [
                const Expanded(child: SizedBox()),
                SizedBox(
                  width: _kNodeCell * 2,
                  child: Text(hostLabel, textAlign: TextAlign.center, style: roleStyle),
                ),
                SizedBox(
                  width: _kArrow,
                  child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary),
                ),
                SizedBox(
                  width: _kNodeCell * 2,
                  child: Text(viewerLabel, textAlign: TextAlign.center, style: roleStyle),
                ),
                const SizedBox(width: _kVerdict),
              ],
            ),
          ),
        ],
      );
    }

    if (compact) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: c.surfaceMuted,
          borderRadius: BorderRadius.circular(ORRadius.lg),
        ),
        child: Row(
          children: [
            Expanded(child: block(hostLabel, hostName, hostSub, CrossAxisAlignment.start)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Icon(Icons.arrow_forward_rounded, size: 16, color: c.textTertiary),
            ),
            Expanded(child: block(viewerLabel, viewerName, viewerSub, CrossAxisAlignment.end)),
          ],
        ),
      );
    }

    // Desktop: aligned exactly over the node columns of the table below.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          const Expanded(child: SizedBox()),
          SizedBox(
            width: _kNodeCell * 2,
            child: block(hostLabel, hostName, hostSub, CrossAxisAlignment.center),
          ),
          SizedBox(
            width: _kArrow,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 9),
              child: Icon(Icons.arrow_forward_rounded, size: 14, color: c.textTertiary),
            ),
          ),
          SizedBox(
            width: _kNodeCell * 2,
            child: block(viewerLabel, viewerName, viewerSub, CrossAxisAlignment.center),
          ),
          const SizedBox(width: _kVerdict),
        ],
      ),
    );
  }
}

class _ChainHeader extends StatelessWidget {
  const _ChainHeader({
    required this.compact,
    required this.showHost,
    required this.localOnly,
  });

  final bool compact;
  final bool showHost;
  final bool localOnly;

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final style = t.caption.copyWith(fontSize: 11, color: c.textTertiary);
    final w = compact ? _kNodeCellCompact : _kNodeCell;
    Widget cell(String s) => SizedBox(
      width: w,
      child: Text(s, textAlign: TextAlign.center, style: style, maxLines: 1, overflow: TextOverflow.clip),
    );
    final screen = zh ? '屏幕' : 'Screen';
    return Container(
      color: c.surfaceMuted,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: Row(
        children: [
          Expanded(
            child: Text(
              compact && showHost
                  ? (localOnly
                      ? (zh ? '作被控 → 作主控' : 'Host → Viewer')
                      : (zh ? '远端 → 本机' : 'Remote → Local'))
                  : (zh ? '能力' : 'Mode'),
              style: style,
            ),
          ),
          if (showHost) ...[
            cell(compact && !localOnly ? (zh ? '远屏' : 'R-Scr') : screen),
            cell(zh ? '编码' : 'Encode'),
            if (!compact) const SizedBox(width: _kArrow),
          ],
          cell(zh ? '解码' : 'Decode'),
          cell(compact && !localOnly && showHost ? (zh ? '本屏' : 'L-Scr') : screen),
          if (!compact)
            SizedBox(
              width: _kVerdict,
              child: Text(zh ? '结果' : 'Result', textAlign: TextAlign.right, style: style),
            ),
        ],
      ),
    );
  }
}

class _ChainRow extends StatelessWidget {
  const _ChainRow({
    required this.row,
    required this.compact,
    required this.showHost,
    required this.expanded,
    this.onTap,
  });

  final CapabilityChainRow row;
  final bool compact;
  final bool showHost;
  final bool expanded;
  final VoidCallback? onTap;

  Color _toneColor(ORColors c, ChainTone tone) => switch (tone) {
    ChainTone.ok => c.online,
    ChainTone.action => c.warning,
    ChainTone.unsupported => c.textSecondary,
    ChainTone.unknown || ChainTone.notApplicable => c.textTertiary,
  };

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final w = compact ? _kNodeCellCompact : _kNodeCell;

    Widget verdict() {
      if (row.active) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: c.online.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            row.verdict,
            style: t.caption.copyWith(fontSize: 11, color: c.online, fontWeight: FontWeight.w600),
          ),
        );
      }
      final color = row.verdictTone == ChainTone.ok ? c.textSecondary : _toneColor(c, row.verdictTone);
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              row.verdict,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.caption.copyWith(color: color, fontWeight: FontWeight.w500),
            ),
          ),
          if (row.expandable)
            AnimatedRotation(
              duration: ORMotion.fast,
              turns: expanded ? 0.25 : 0,
              child: Icon(AppIcons.chevronRight, size: 14, color: color),
            ),
        ],
      );
    }

    final nodes = <Widget>[
      if (showHost) ...[
        _NodeCell(node: row.hostScreen, width: w, compact: compact),
        _NodeCell(node: row.hostEncode, width: w, compact: compact),
        if (!compact)
          SizedBox(
            width: _kArrow,
            child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary.withValues(alpha: 0.6)),
          ),
      ],
      _NodeCell(node: row.viewerDecode, width: w, compact: compact),
      _NodeCell(node: row.viewerScreen, width: w, compact: compact),
    ];

    final subtitle = row.active
        ? (zh ? '当前使用' : 'In use')
        : row.detail.isNotEmpty
            ? row.detail
            : row.verdict;
    final subtitleColor = row.active
        ? c.online
        : row.verdictTone == ChainTone.ok
            ? c.textTertiary
            : _toneColor(c, row.verdictTone);

    return ORPressable(
      onTap: onTap,
      builder: (context, s) => Container(
        color: onTap == null
            ? Colors.transparent
            : s.pressed
                ? c.pressed
                : s.hovered
                    ? c.hover
                    : Colors.transparent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 14, vertical: compact ? 9 : 10),
              child: Row(
                children: [
                  Expanded(
                    child: compact
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(row.title, style: t.bodyStrong.copyWith(fontSize: 13.5)),
                              const SizedBox(height: 1),
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      subtitle,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: t.caption.copyWith(fontSize: 11.5, color: subtitleColor),
                                    ),
                                  ),
                                  if (row.expandable)
                                    Icon(
                                      expanded ? AppIcons.chevronDown : AppIcons.chevronRight,
                                      size: 13,
                                      color: subtitleColor,
                                    ),
                                ],
                              ),
                            ],
                          )
                        : Text(
                            row.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.bodyStrong.copyWith(fontSize: 13),
                          ),
                  ),
                  ...nodes,
                  if (!compact)
                    SizedBox(
                      width: _kVerdict,
                      child: Align(alignment: Alignment.centerRight, child: verdict()),
                    ),
                ],
              ),
            ),
            AnimatedSize(
              duration: ORMotion.normal,
              curve: ORMotion.standard,
              alignment: Alignment.topCenter,
              child: expanded && row.expandable
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(14, 0, 14, 11),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(
                            child: Text(
                              row.actionTip,
                              style: t.caption.copyWith(color: c.textSecondary, height: 1.45),
                            ),
                          ),
                          if (row.openDisplaySettings && _canOpenDisplaySettings) ...[
                            const SizedBox(width: 10),
                            ORButton(
                              label: zh ? '打开显示设置' : 'Display settings',
                              size: ORButtonSize.small,
                              variant: ORButtonVariant.secondary,
                              onPressed: _openDisplaySettings,
                            ),
                          ],
                        ],
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ),
      ),
    );
  }
}

/// One node of the chain. Desktop: ✓ / short label pill; compact: glyph only.
class _NodeCell extends StatelessWidget {
  const _NodeCell({required this.node, required this.width, required this.compact});

  final ChainNode node;
  final double width;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    final t = context.or.text;
    Widget child;
    switch (node.tone) {
      case ChainTone.ok:
        child = node.label.isNotEmpty && !compact
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.check_rounded, size: 13, color: c.online),
                  const SizedBox(width: 2),
                  Text(node.label, style: t.caption.copyWith(fontSize: 11, color: c.textSecondary)),
                ],
              )
            : Icon(Icons.check_rounded, size: 15, color: c.online);
      case ChainTone.notApplicable:
        child = Text('·', style: t.caption.copyWith(color: c.textTertiary.withValues(alpha: 0.6)));
      case ChainTone.unknown:
        child = Text(
          node.label.isNotEmpty && !compact ? node.label : '?',
          style: t.caption.copyWith(fontSize: 11, color: c.textTertiary),
        );
      case ChainTone.unsupported:
      case ChainTone.action:
        final action = node.tone == ChainTone.action;
        final fg = action ? c.warning : c.textSecondary;
        final bg = action
            ? c.warning.withValues(alpha: 0.14)
            : c.textSecondary.withValues(alpha: 0.10);
        child = Container(
          padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 5, vertical: 2),
          decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(5)),
          child: compact
              ? Text(
                  action ? '!' : '○',
                  style: t.caption.copyWith(fontSize: 11, color: fg, fontWeight: FontWeight.w700),
                )
              : FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    node.label,
                    maxLines: 1,
                    style: t.caption.copyWith(fontSize: 11, color: fg, fontWeight: FontWeight.w500),
                  ),
                ),
        );
    }
    return SizedBox(
      width: width,
      child: Center(
        child: compact && node.label.isNotEmpty && node.blocked
            ? Tooltip(message: node.label, child: child)
            : child,
      ),
    );
  }
}

class _ChainLegend extends StatelessWidget {
  const _ChainLegend();

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final style = t.caption.copyWith(fontSize: 11, color: c.textTertiary);
    Widget item(Widget glyph, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [glyph, const SizedBox(width: 4), Text(label, style: style)],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Wrap(
        spacing: 14,
        runSpacing: 4,
        children: [
          item(Icon(Icons.check_rounded, size: 13, color: c.online), zh ? '支持' : 'Supported'),
          item(Text('○', style: style.copyWith(color: c.textSecondary, fontWeight: FontWeight.w700)), zh ? '硬件不支持' : 'Hardware limit'),
          item(Text('!', style: style.copyWith(color: c.warning, fontWeight: FontWeight.w700)), zh ? '可设置开启' : 'Fixable'),
          item(Text('·', style: style), zh ? '不涉及' : 'N/A'),
        ],
      ),
    );
  }
}

// ============================================================================
// Hardware table: 4-capability matrix, local/remote pinned on top
// ============================================================================

class _CatalogState {
  _CatalogState(this.category);

  HardwareCategory category;
  String query = '';
  final Set<String> expandedIds = <String>{};
  final TextEditingController search = TextEditingController();

  void dispose() => search.dispose();
}

class _HardwareMatrixPane extends StatelessWidget {
  const _HardwareMatrixPane({
    required this.state,
    required this.pinned,
    required this.compact,
    required this.onChanged,
  });

  final _CatalogState state;
  final List<_PinnedEntry> pinned;
  final bool compact;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final hPad = compact ? 16.0 : 18.0;
    final cellW = compact ? _kMatrixCellCompact : _kMatrixCell;
    final searching = state.query.trim().isNotEmpty;
    final entries = _filterEntries(category: state.category, query: state.query);
    final grouped = <HardwareVendor, List<HardwareSupportEntry>>{};
    for (final v in [..._vendorsFor(HardwareCategory.desktop), ..._vendorsFor(HardwareCategory.mobile)]) {
      final list = entries.where((e) => e.vendor == v).toList();
      if (list.isNotEmpty) grouped[v] = list;
    }
    final headStyle = t.caption.copyWith(fontSize: 11, color: c.textTertiary);

    Widget group(String title, List<Widget> rows) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Text(
            title,
            style: t.caption.copyWith(color: c.textSecondary, fontWeight: FontWeight.w600),
          ),
        ),
        ORCard(
          padding: EdgeInsets.zero,
          clip: true,
          radius: compact ? ORRadius.lg : ORRadius.md,
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) const ORDivider(indent: 14),
                rows[i],
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
      ],
    );

    Widget row(HardwareSupportEntry e, {String? pin, String keyPrefix = ''}) => _MatrixRow(
      key: ValueKey('$keyPrefix${e.id}'),
      entry: e,
      pin: pin,
      cellWidth: cellW,
      compact: compact,
      expanded: searching || state.expandedIds.contains('$keyPrefix${e.id}'),
      onTap: () {
        final id = '$keyPrefix${e.id}';
        if (!state.expandedIds.remove(id)) state.expandedIds.add(id);
        onChanged();
      },
    );

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, compact ? 4 : 12, hPad, 10),
          child: Row(
            children: [
              SizedBox(
                width: compact ? 112 : 120,
                child: ORSegmented<HardwareCategory>(
                  value: state.category,
                  segments: [
                    ORSegment(value: HardwareCategory.desktop, label: zh ? '桌面' : 'Desktop'),
                    ORSegment(value: HardwareCategory.mobile, label: zh ? '移动' : 'Mobile'),
                  ],
                  onChanged: (next) {
                    state.category = next;
                    onChanged();
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ORTextField(
                  controller: state.search,
                  dense: true,
                  prefixIcon: Icons.search_rounded,
                  placeholder: zh ? '搜显卡或芯片…' : 'Search GPU or chip…',
                  onChanged: (q) {
                    state.query = q;
                    onChanged();
                  },
                  suffix: state.query.isEmpty
                      ? null
                      : GestureDetector(
                          onTap: () {
                            state.search.clear();
                            state.query = '';
                            onChanged();
                          },
                          child: Icon(AppIcons.close, size: 14, color: c.textTertiary),
                        ),
                ),
              ),
            ],
          ),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(hPad + 14, 6, hPad + 18, 6),
          decoration: BoxDecoration(
            color: c.surfaceMuted,
            border: Border.symmetric(horizontal: BorderSide(color: c.divider, width: 0.75)),
          ),
          child: Row(
            children: [
              Expanded(child: Text(zh ? '芯片' : 'Chip', style: headStyle)),
              for (final h in const ['H.265', 'AV1', '4:4:4', 'HDR10'])
                SizedBox(
                  width: cellW,
                  child: Text(h, textAlign: TextAlign.center, style: headStyle),
                ),
            ],
          ),
        ),
        Expanded(
          child: entries.isEmpty && (searching || pinned.isEmpty)
              ? Center(
                  child: Text(
                    zh ? '没有匹配的显卡或芯片记录' : 'No matching hardware entries',
                    style: t.body.copyWith(color: c.textSecondary),
                  ),
                )
              : ListView(
                  padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 16),
                  children: [
                    if (!searching && pinned.isNotEmpty)
                      group(
                        pinned.length > 1 ? (zh ? '本机 / 远端' : 'Local / Remote') : pinned.first.label,
                        [for (final p in pinned) row(p.entry, pin: p.label, keyPrefix: 'pin-')],
                      ),
                    for (final g in grouped.entries)
                      group(zh ? g.key.zh : g.key.en, [for (final e in g.value) row(e)]),
                  ],
                ),
        ),
        Container(
          width: double.infinity,
          padding: EdgeInsets.fromLTRB(hPad + 4, 8, hPad, 10),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: c.divider, width: 0.75)),
          ),
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                zh ? '桌面每格：左硬解 · 右硬编；移动只列硬解' : 'Desktop cell: decode | encode; mobile: decode only',
                style: headStyle,
              ),
              for (final s in const [SupportStatus.yes, SupportStatus.partial, SupportStatus.unknown, SupportStatus.no])
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _StatusDot(status: s),
                    const SizedBox(width: 4),
                    Text(_statusLabel(s, zh), style: headStyle),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MatrixRow extends StatelessWidget {
  const _MatrixRow({
    super.key,
    required this.entry,
    required this.cellWidth,
    required this.compact,
    required this.expanded,
    required this.onTap,
    this.pin,
  });

  final HardwareSupportEntry entry;
  final double cellWidth;
  final bool compact;
  final bool expanded;
  final VoidCallback onTap;
  final String? pin;

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final c = context.or.colors;
    final t = context.or.text;
    final desktop = entry.category == HardwareCategory.desktop;
    final note = zh ? entry.noteZh : entry.noteEn;
    final cells = <(String, SupportStatus, SupportStatus)>[
      ('H.265', entry.decodeH265, entry.encodeH265),
      ('AV1', entry.decodeAv1, entry.encodeAv1),
      ('4:4:4', entry.decode444, entry.encode444),
      ('HDR10', entry.decodeHdr10, entry.encodeHdr10),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ORPressable(
          onTap: onTap,
          builder: (context, s) => Container(
            color: s.pressed
                ? c.pressed
                : s.hovered
                    ? c.hover
                    : pin != null
                        ? c.accent.withValues(alpha: 0.06)
                        : Colors.transparent,
            padding: const EdgeInsets.fromLTRB(14, 9, 0, 9),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (pin != null) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: c.accent,
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                pin!,
                                style: t.caption.copyWith(fontSize: 10.5, color: c.onAccent, fontWeight: FontWeight.w600),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              zh ? entry.generationZh : entry.generationEn,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.bodyStrong.copyWith(fontSize: 13),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        zh ? entry.shortModelsZh : entry.shortModelsEn,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.caption.copyWith(fontSize: 11.5, color: c.textSecondary),
                      ),
                    ],
                  ),
                ),
                for (final (name, dec, enc) in cells)
                  SizedBox(
                    width: cellWidth,
                    child: Tooltip(
                      message: desktop
                          ? (zh
                              ? '$name · 硬解${_statusLabel(dec, true)} · 硬编${_statusLabel(enc, true)}'
                              : '$name · decode ${_statusLabel(dec, false)} · encode ${_statusLabel(enc, false)}')
                          : (zh ? '$name · 硬解${_statusLabel(dec, true)}' : '$name · decode ${_statusLabel(dec, false)}'),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _StatusDot(status: dec),
                          if (desktop) ...[
                            const SizedBox(width: 4),
                            _StatusDot(status: enc),
                          ],
                        ],
                      ),
                    ),
                  ),
                SizedBox(
                  width: 18,
                  child: AnimatedRotation(
                    duration: ORMotion.fast,
                    turns: expanded ? 0.5 : 0,
                    child: Icon(AppIcons.chevronDown, size: 14, color: c.textTertiary),
                  ),
                ),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: ORMotion.normal,
          curve: ORMotion.standard,
          alignment: Alignment.topCenter,
          child: expanded
              ? Container(
                  width: double.infinity,
                  color: c.surfaceMuted,
                  padding: const EdgeInsets.fromLTRB(14, 9, 14, 11),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.models,
                        style: t.caption.copyWith(color: c.textPrimary, height: 1.45),
                      ),
                      if (note.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(note, style: t.caption.copyWith(color: c.textSecondary, height: 1.45)),
                      ],
                    ],
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.status});

  final SupportStatus status;

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    const size = 9.0;
    return switch (status) {
      SupportStatus.yes => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(shape: BoxShape.circle, color: c.online),
      ),
      SupportStatus.partial => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(shape: BoxShape.circle, color: c.warning),
      ),
      SupportStatus.unknown => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: c.textSecondary, width: 1.3),
        ),
        child: Container(
          width: 3,
          height: 3,
          decoration: BoxDecoration(shape: BoxShape.circle, color: c.textSecondary),
        ),
      ),
      SupportStatus.no => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: c.textTertiary.withValues(alpha: 0.7), width: 1.3),
        ),
      ),
    };
  }
}
