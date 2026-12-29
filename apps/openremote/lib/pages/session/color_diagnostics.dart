// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';

/// Canonical feature identifiers matching wire color codec names.
enum ColorFeature {
  hevc444('h265-444'),
  hevcHdr('h265-hdr');

  const ColorFeature(this.codec);
  final String codec;

  static ColorFeature fromCodec(String codec) =>
      codec == 'h265-hdr' ? hevcHdr : hevc444;
}

/// All video codec and colour capabilities shown in the connection comparison
/// table and hardware support catalog.
enum VideoCapability {
  h264('h264'),
  h265('h265'),
  av1('av1'),
  hevc444('h265-444'),
  hevcHdr('h265-hdr');

  const VideoCapability(this.codec);
  final String codec;

  static VideoCapability fromCodec(String codec) => switch (codec) {
    'h264' => h264,
    'h265' => h265,
    'av1' => av1,
    'h265-444' => hevc444,
    'h265-hdr' => hevcHdr,
    _ => h265,
  };
}

/// Reason codes emitted by host/viewer native diagnostics.
/// Mirrors `internal/hostio/color_diagnostics.go`.
class ColorReasons {
  static const ok = 'ok';
  static const softwareOnly = 'software_only';
  static const macosNoHw444Encode = 'macos_no_hw_444_encode';
  static const hwEncodeUnsupported = 'hw_encode_unsupported';
  static const hwDecodeUnsupported = 'hw_decode_unsupported';
  static const osTooOld = 'os_too_old';
  static const archUnsupported = 'arch_unsupported';
  static const softwareDecodeEnabled = 'software_decode_enabled';
  static const displayHdrOff = 'display_hdr_off';
  static const displayNoEdr = 'display_no_edr';
  static const displayNoHdr10 = 'display_no_hdr10';
  static const virtualDisplayNoHdr = 'virtual_display_no_hdr';
  static const headlessNoHdrOutput = 'headless_no_hdr_output';
  static const d3dUnavailable = 'd3d_unavailable';
  static const dxvaUnsupported = 'dxva_unsupported';
  static const probeFailed = 'probe_failed';
  static const probeTimeout = 'probe_timeout';
  static const probeChromaSubsampled = 'probe_chroma_subsampled';
  static const noNativeSurface = 'no_native_surface';
  static const headroomUnavailable = 'headroom_unavailable';
  static const platformUnsupported = 'platform_unsupported';
}

@immutable
class ColorCapabilityDiag {
  const ColorCapabilityDiag({
    required this.supported,
    this.reason = '',
    this.detail = '',
  });

  final bool supported;
  final String reason;
  final String detail;

  Map<String, Object?> toJson() => {
    'supported': supported,
    if (reason.isNotEmpty) 'reason': reason,
    if (detail.isNotEmpty) 'detail': detail,
  };

  static ColorCapabilityDiag? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final supported = raw['supported'] == true;
    final reason = raw['reason'] is String ? raw['reason'] as String : '';
    final detail = raw['detail'] is String ? raw['detail'] as String : '';
    return ColorCapabilityDiag(
      supported: supported,
      reason: supported && reason.isEmpty ? ColorReasons.ok : reason,
      detail: detail,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ColorCapabilityDiag &&
      other.supported == supported &&
      other.reason == reason &&
      other.detail == detail;

  @override
  int get hashCode => Object.hash(supported, reason, detail);
}

@immutable
class ColorEnvironmentDiag {
  const ColorEnvironmentDiag({
    this.role = '',
    this.os = '',
    this.osVersion = '',
    this.chip = '',
    this.driverVersion = '',
    this.displayHdrState = '',
    this.displayHdrDetail = '',
    this.softwareDecode = false,
    this.nativeVideo = false,
  });

  final String role;
  final String os;
  final String osVersion;
  final String chip;
  final String driverVersion;
  final String displayHdrState;
  final String displayHdrDetail;
  final bool softwareDecode;
  final bool nativeVideo;

  Map<String, Object?> toJson() => {
    if (role.isNotEmpty) 'role': role,
    if (os.isNotEmpty) 'os': os,
    if (osVersion.isNotEmpty) 'osVersion': osVersion,
    if (chip.isNotEmpty) 'chip': chip,
    if (driverVersion.isNotEmpty) 'driverVersion': driverVersion,
    if (displayHdrState.isNotEmpty) 'displayHdrState': displayHdrState,
    if (displayHdrDetail.isNotEmpty) 'displayHdrDetail': displayHdrDetail,
    if (softwareDecode) 'softwareDecode': true,
    if (nativeVideo) 'nativeVideo': true,
  };

  static ColorEnvironmentDiag fromJson(Object? raw) {
    if (raw is! Map) return const ColorEnvironmentDiag();
    String str(String key) => raw[key] is String ? raw[key] as String : '';
    return ColorEnvironmentDiag(
      role: str('role'),
      os: str('os'),
      osVersion: str('osVersion'),
      chip: str('chip'),
      driverVersion: str('driverVersion'),
      displayHdrState: str('displayHdrState'),
      displayHdrDetail: str('displayHdrDetail'),
      softwareDecode: raw['softwareDecode'] == true,
      nativeVideo: raw['nativeVideo'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ColorEnvironmentDiag &&
      other.role == role &&
      other.os == os &&
      other.osVersion == osVersion &&
      other.chip == chip &&
      other.driverVersion == driverVersion &&
      other.displayHdrState == displayHdrState &&
      other.displayHdrDetail == displayHdrDetail &&
      other.softwareDecode == softwareDecode &&
      other.nativeVideo == nativeVideo;

  @override
  int get hashCode => Object.hash(
    role,
    os,
    osVersion,
    chip,
    driverVersion,
    displayHdrState,
    displayHdrDetail,
    softwareDecode,
    nativeVideo,
  );
}

@immutable
class ColorDiagnostics {
  const ColorDiagnostics({
    this.h264,
    this.h265,
    this.av1,
    required this.hevc444,
    required this.hevcHdr,
    required this.env,
  });

  final ColorCapabilityDiag? h264;
  final ColorCapabilityDiag? h265;
  final ColorCapabilityDiag? av1;
  final ColorCapabilityDiag hevc444;
  final ColorCapabilityDiag hevcHdr;
  final ColorEnvironmentDiag env;

  ColorCapabilityDiag forFeature(ColorFeature feature) =>
      feature == ColorFeature.hevcHdr ? hevcHdr : hevc444;

  ColorCapabilityDiag? forCapability(VideoCapability cap) => switch (cap) {
    VideoCapability.h264 => h264,
    VideoCapability.h265 => h265,
    VideoCapability.av1 => av1,
    VideoCapability.hevc444 => hevc444,
    VideoCapability.hevcHdr => hevcHdr,
  };

  Map<String, Object?> toJson() => {
    if (h264 != null) 'h264': h264!.toJson(),
    if (h265 != null) 'h265': h265!.toJson(),
    if (av1 != null) 'av1': av1!.toJson(),
    'hevc444': hevc444.toJson(),
    'hevcHdr': hevcHdr.toJson(),
    'env': env.toJson(),
  };

  static ColorDiagnostics? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final c444 = ColorCapabilityDiag.fromJson(raw['hevc444']);
    final cHdr = ColorCapabilityDiag.fromJson(raw['hevcHdr']);
    if (c444 == null || cHdr == null) return null;
    return ColorDiagnostics(
      h264: ColorCapabilityDiag.fromJson(raw['h264']),
      h265: ColorCapabilityDiag.fromJson(raw['h265']),
      av1: ColorCapabilityDiag.fromJson(raw['av1']),
      hevc444: c444,
      hevcHdr: cHdr,
      env: ColorEnvironmentDiag.fromJson(raw['env']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ColorDiagnostics &&
      other.h264 == h264 &&
      other.h265 == h265 &&
      other.av1 == av1 &&
      other.hevc444 == hevc444 &&
      other.hevcHdr == hevcHdr &&
      other.env == env;

  @override
  int get hashCode => Object.hash(h264, h265, av1, hevc444, hevcHdr, env);
}

enum ColorBlockerSide {
  none,
  hdrConflict,
  viewerOnly,
  hostOnly,
  both,
  oldHost,
  runtimeFailed,
  unknown,
}

@immutable
class ColorAttribution {
  const ColorAttribution({
    required this.feature,
    required this.side,
    required this.viewer,
    required this.host,
    required this.negotiated,
    this.runtimeError,
  });

  final ColorFeature feature;
  final ColorBlockerSide side;
  final ColorDiagnostics? viewer;
  final ColorDiagnostics? host;
  final bool negotiated;
  final String? runtimeError;

  static ColorAttribution evaluate({
    required ColorFeature feature,
    required bool negotiated,
    required bool hdrActive,
    required ColorDiagnostics? viewer,
    required ColorDiagnostics? host,
    String? runtimeError,
  }) {
    if (feature == ColorFeature.hevc444 && hdrActive) {
      return ColorAttribution(
        feature: feature,
        side: ColorBlockerSide.hdrConflict,
        viewer: viewer,
        host: host,
        negotiated: negotiated,
      );
    }
    if (negotiated) {
      return ColorAttribution(
        feature: feature,
        side: ColorBlockerSide.none,
        viewer: viewer,
        host: host,
        negotiated: true,
      );
    }
    final vCap = viewer?.forFeature(feature);
    final hCap = host?.forFeature(feature);
    final vBlocked = vCap != null && !vCap.supported;
    final hBlocked = hCap != null && !hCap.supported;
    final bothClaimSupported =
        vCap != null && vCap.supported && hCap != null && hCap.supported;
    final side = switch ((vBlocked, hBlocked, vCap != null && hCap == null, bothClaimSupported)) {
      (true, true, _, _) => ColorBlockerSide.both,
      (true, false, _, _) => ColorBlockerSide.viewerOnly,
      (false, true, _, _) => ColorBlockerSide.hostOnly,
      (false, false, true, _) => ColorBlockerSide.oldHost,
      (false, false, false, true) => ColorBlockerSide.runtimeFailed,
      _ => ColorBlockerSide.unknown,
    };
    return ColorAttribution(
      feature: feature,
      side: side,
      viewer: viewer,
      host: host,
      negotiated: false,
      runtimeError: runtimeError,
    );
  }
}

/// Tone of one node in the capability chain
/// (remote screen → remote encode → local decode → local screen).
///
/// Colour semantics: [unsupported] is a permanent hardware/system limit (grey),
/// [action] is something the user can fix (amber). Red is reserved for runtime
/// failures and never used for a chain node.
enum ChainTone { ok, unsupported, action, unknown, notApplicable }

@immutable
class ChainNode {
  const ChainNode(this.tone, {this.label = '', this.reason = ''});

  static const notApplicable = ChainNode(ChainTone.notApplicable);

  final ChainTone tone;

  /// 2–5 character label, shown only for blocked or noteworthy nodes.
  final String label;
  final String reason;

  bool get blocked =>
      tone == ChainTone.unsupported || tone == ChainTone.action;

  @override
  bool operator ==(Object other) =>
      other is ChainNode &&
      other.tone == tone &&
      other.label == label &&
      other.reason == reason;

  @override
  int get hashCode => Object.hash(tone, label, reason);
}

/// One row of the "编解码与显示能力" overview: the chain of nodes a codec or
/// colour mode has to pass, plus a one-word verdict.
@immutable
class CapabilityChainRow {
  const CapabilityChainRow({
    required this.capability,
    required this.title,
    required this.active,
    required this.hostScreen,
    required this.hostEncode,
    required this.viewerDecode,
    required this.viewerScreen,
    required this.verdict,
    required this.verdictTone,
    this.detail = '',
    this.actionTip = '',
    this.openDisplaySettings = false,
  });

  final VideoCapability capability;
  final String title;
  final bool active;
  final ChainNode hostScreen;
  final ChainNode hostEncode;
  final ChainNode viewerDecode;
  final ChainNode viewerScreen;

  /// One-word result shown in the right-hand column (desktop).
  final String verdict;
  final ChainTone verdictTone;

  /// "远端编码：Mac 不支持" style description of every blocked node (mobile
  /// subtitle); empty when nothing blocks.
  final String detail;

  /// Concrete fix for the first user-fixable node; rows with a tip expand.
  final String actionTip;

  /// The fix is "turn on HDR in this device's display settings".
  final bool openDisplaySettings;

  bool get expandable => actionTip.isNotEmpty;

  List<ChainNode> get nodes => [hostScreen, hostEncode, viewerDecode, viewerScreen];
}

const _hostDisplayReasons = <String>{
  ColorReasons.displayHdrOff,
  ColorReasons.displayNoEdr,
  ColorReasons.displayNoHdr10,
  ColorReasons.virtualDisplayNoHdr,
  ColorReasons.headlessNoHdrOutput,
};

const _viewerDisplayReasons = <String>{
  ColorReasons.displayHdrOff,
  ColorReasons.displayNoEdr,
  ColorReasons.displayNoHdr10,
  ColorReasons.virtualDisplayNoHdr,
  ColorReasons.headroomUnavailable,
  ColorReasons.noNativeSurface,
};

bool _isMobileOs(String os) {
  final o = os.toLowerCase();
  return o.contains('ios') || o.contains('android') || o.contains('ipad');
}

/// Ultra-short node label for a blocking reason code.
String chainNodeLabel(
  String reason, {
  required bool isHost,
  required bool zh,
}) =>
    switch (reason) {
      ColorReasons.softwareDecodeEnabled => zh ? '已开软解' : 'SW decode',
      ColorReasons.displayHdrOff => zh ? '未开 HDR' : 'HDR off',
      ColorReasons.displayNoEdr => isHost
          ? (zh ? '未开 HDR' : 'HDR off')
          : (zh ? '无 EDR' : 'No EDR'),
      ColorReasons.displayNoHdr10 => zh ? '屏不支持' : 'No HDR10',
      ColorReasons.virtualDisplayNoHdr => zh ? '虚拟屏无HDR' : 'Virtual SDR',
      ColorReasons.headlessNoHdrOutput => zh ? '无 HDR 屏' : 'No HDR out',
      ColorReasons.macosNoHw444Encode => zh ? 'Mac 不支持' : 'No macOS API',
      ColorReasons.probeChromaSubsampled => zh ? '驱动降采样' : 'Subsampled',
      ColorReasons.osTooOld => zh ? '系统过旧' : 'OS too old',
      ColorReasons.archUnsupported => zh ? '非 M 芯片' : 'Intel Mac',
      ColorReasons.hwEncodeUnsupported => zh ? '无硬编' : 'No HW enc',
      ColorReasons.hwDecodeUnsupported ||
      ColorReasons.dxvaUnsupported =>
        zh ? '无硬解' : 'No HW dec',
      ColorReasons.headroomUnavailable => zh ? '亮度受限' : 'No headroom',
      ColorReasons.noNativeSurface => zh ? '兼容渲染' : 'Compat view',
      ColorReasons.d3dUnavailable => zh ? 'D3D 异常' : 'No D3D11',
      ColorReasons.probeFailed ||
      ColorReasons.probeTimeout =>
        zh ? '探测失败' : 'Probe failed',
      ColorReasons.platformUnsupported => zh ? '平台不支持' : 'Platform',
      _ => zh ? '不支持' : 'Unsupported',
    };

/// Short verdict for a user-fixable blocker (without the side prefix).
String _actionVerdict(String reason, {required bool isHost, required bool zh}) =>
    switch (reason) {
      ColorReasons.displayHdrOff ||
      ColorReasons.virtualDisplayNoHdr ||
      ColorReasons.headlessNoHdrOutput =>
        zh ? '需开启 HDR' : 'Turn on HDR',
      ColorReasons.displayNoEdr => isHost
          ? (zh ? '需开启 HDR' : 'Turn on HDR')
          : (zh ? '需换 HDR 屏' : 'Use HDR screen'),
      ColorReasons.softwareDecodeEnabled => zh ? '需切硬解' : 'Use HW decode',
      ColorReasons.osTooOld => zh ? '需升级系统' : 'Update OS',
      ColorReasons.headroomUnavailable => zh ? '需解除限亮' : 'Lift brightness cap',
      _ => zh ? '需调整' : 'Needs setup',
    };

/// Concise 1-line fix tip ONLY for issues the user can act on (e.g. turning on
/// HDR, switching back to hardware decode, updating OS). Returns empty string
/// for permanent hardware limits so the detail page stays clutter-free.
String actionableFixTip(
  String reason, {
  required String os,
  required bool isHost,
  required bool zh,
  bool localSelfCheck = false,
}) {
  final osLower = os.toLowerCase();
  final remoteSide = isHost && !localSelfCheck;
  final sideZh = remoteSide ? '远端' : '本机';
  final sideEn = remoteSide ? 'remote' : 'local';
  return switch (reason) {
    ColorReasons.displayHdrOff when osLower.contains('win') => zh
        ? '前往$sideZh「系统设置 → 系统 → 屏幕」开启「使用 HDR」${localSelfCheck ? "后点击刷新" : "后重连"}。'
        : 'Enable System → Display → Use HDR on the $sideEn PC${localSelfCheck ? ", then refresh" : ", then reconnect"}.',
    ColorReasons.displayHdrOff => zh
        ? '前往$sideZh系统显示设置开启 HDR ${localSelfCheck ? "后点击刷新" : "后重连"}。'
        : 'Enable HDR in display settings on the $sideEn device${localSelfCheck ? ", then refresh" : ", then reconnect"}.',
    ColorReasons.displayNoEdr when isHost && osLower.contains('mac') => zh
        ? '前往$sideZh「系统设置 → 显示器」开启 HDR 后重试。'
        : 'Enable HDR in System Settings → Displays on the $sideEn Mac.',
    ColorReasons.displayNoEdr when !isHost => zh
        ? '将窗口移至支持 HDR/EDR 的屏幕后重试。'
        : 'Move the window to an HDR/EDR-capable display.',
    ColorReasons.virtualDisplayNoHdr => zh
        ? '切回已开启 HDR 的物理屏，或在支持 HDR 的虚拟屏上开启系统 HDR。'
        : 'Switch to an HDR-enabled physical display or enable HDR on the virtual display.',
    ColorReasons.headlessNoHdrOutput => zh
        ? '连接 HDR 显示器或启用支持 HDR 的虚拟屏并开启系统 HDR。'
        : 'Connect an HDR display or enable an HDR-capable virtual display.',
    ColorReasons.softwareDecodeEnabled => zh
        ? '在控制菜单「画质 → 本机解码」切回「硬件解码」即可恢复。'
        : 'Switch Quality → Local decoding back to Hardware in the control menu.',
    ColorReasons.osTooOld when osLower.contains('mac') => zh
        ? 'macOS 被控端 HDR10 需升级至 macOS 15 及以上。'
        : 'macOS host HDR10 requires macOS 15 or newer.',
    ColorReasons.osTooOld when osLower.contains('android') => zh
        ? 'Android HDR10 显示需 Android 14 及以上。'
        : 'Android HDR10 display requires Android 14 or newer.',
    ColorReasons.osTooOld when osLower.contains('ios') => zh
        ? 'iOS HDR10 需升级至 iOS 17 及以上。'
        : 'iOS HDR10 requires iOS 17 or newer.',
    ColorReasons.headroomUnavailable => zh
        ? '关闭低电量/亮度限制模式并确保屏幕处于 HDR 状态。'
        : 'Disable Low Power Mode or brightness caps so HDR headroom activates.',
    _ => '',
  };
}

/// Builds the 5-row capability chain table for the active connection, or for
/// the Settings self-check when [localOnly] is true (then `host` is this
/// device acting as host and `viewer` is this device acting as viewer).
List<CapabilityChainRow> buildCapabilityChainRows({
  required String? activeCodec,
  required Map<String, bool> codecOptions,
  required Set<String> softwareCodecs,
  required ColorDiagnostics? viewer,
  required ColorDiagnostics? host,
  required bool zh,
  bool localOnly = false,
}) {
  final viewerOs = viewer?.env.os ?? '';
  final hostOs = host?.env.os ?? '';
  final items = <(VideoCapability cap, String title)>[
    (VideoCapability.h264, 'H.264'),
    (VideoCapability.h265, 'H.265'),
    (VideoCapability.av1, 'AV1'),
    (VideoCapability.hevc444, zh ? '真彩 4:4:4' : 'True Colour 4:4:4'),
    (VideoCapability.hevcHdr, 'HDR10'),
  ];

  String tipFor(String reason, {required bool isHost, required String os}) {
    // "Move the window to an HDR screen" makes no sense on a phone/tablet.
    if (reason == ColorReasons.displayNoEdr && !isHost && _isMobileOs(os)) {
      return '';
    }
    return actionableFixTip(
      reason,
      os: os,
      isHost: isHost,
      zh: zh,
      localSelfCheck: localOnly,
    );
  }

  ChainNode blockedNode(String reason, {required bool isHost, required String os}) {
    final fixable = tipFor(reason, isHost: isHost, os: os).isNotEmpty;
    return ChainNode(
      fixable ? ChainTone.action : ChainTone.unsupported,
      label: chainNodeLabel(reason, isHost: isHost, zh: zh),
      reason: reason,
    );
  }

  ChainNode screenFromState(String state, {required bool isHost, required String os}) {
    final reason = switch (state) {
      'enabled' => ColorReasons.ok,
      'disabled' => ColorReasons.displayHdrOff,
      'unsupported' => ColorReasons.displayNoHdr10,
      'virtual_unsupported' => ColorReasons.virtualDisplayNoHdr,
      'headless' => ColorReasons.headlessNoHdrOutput,
      _ => '',
    };
    if (reason == ColorReasons.ok) return const ChainNode(ChainTone.ok);
    if (reason.isEmpty) return const ChainNode(ChainTone.unknown);
    return blockedNode(reason, isHost: isHost, os: os);
  }

  /// Codec node (encode or decode) for one endpoint.
  ChainNode codecNode(
    ColorDiagnostics? d,
    VideoCapability cap, {
    required bool isHost,
    required bool offered,
    required bool softwareLocal,
    required String os,
  }) {
    final c = d?.forCapability(cap);
    final displayReasons = isHost ? _hostDisplayReasons : _viewerDisplayReasons;
    if (c != null) {
      if (c.supported || displayReasons.contains(c.reason)) {
        final soft = c.reason == ColorReasons.softwareOnly || (!isHost && softwareLocal);
        return ChainNode(
          ChainTone.ok,
          label: soft ? (zh ? '软件' : 'Software') : '',
        );
      }
      return blockedNode(c.reason, isHost: isHost, os: os);
    }
    // Endpoint didn't report this codec (older peer or partial probe).
    if (offered) {
      return ChainNode(
        ChainTone.ok,
        label: !isHost && softwareLocal ? (zh ? '软件' : 'Software') : '',
      );
    }
    final mac = os.toLowerCase().contains('mac');
    if (isHost && mac && cap == VideoCapability.av1) {
      return blockedNode(ColorReasons.hwEncodeUnsupported, isHost: true, os: os);
    }
    if (isHost && mac && cap == VideoCapability.hevc444) {
      return blockedNode(ColorReasons.macosNoHw444Encode, isHost: true, os: os);
    }
    return ChainNode(
      ChainTone.unknown,
      label: d == null && isHost && !localOnly ? (zh ? '未上报' : 'Unknown') : '',
    );
  }

  /// HDR screen node for one endpoint.
  ChainNode screenNode(ColorDiagnostics? d, {required bool isHost, required String os}) {
    if (d == null) return const ChainNode(ChainTone.unknown);
    final c = d.hevcHdr;
    final displayReasons = isHost ? _hostDisplayReasons : _viewerDisplayReasons;
    if (c.supported) return const ChainNode(ChainTone.ok);
    if (displayReasons.contains(c.reason)) {
      return blockedNode(c.reason, isHost: isHost, os: os);
    }
    return screenFromState(d.env.displayHdrState, isHost: isHost, os: os);
  }

  final hostShown = !localOnly || host != null;
  final hostSide = localOnly ? (zh ? '作被控' : 'As host') : (zh ? '远端' : 'Remote');
  final viewerSide = localOnly ? (zh ? '作主控' : 'As viewer') : (zh ? '本机' : 'Local');

  return [
    for (final (cap, title) in items)
      () {
        final offered = codecOptions.containsKey(cap.codec);
        final swLocal = softwareCodecs.contains(cap.codec);
        final hdr = cap == VideoCapability.hevcHdr;

        final hostEncode = hostShown
            ? codecNode(host, cap, isHost: true, offered: offered, softwareLocal: false, os: hostOs)
            : ChainNode.notApplicable;
        final viewerDecode = codecNode(
          viewer,
          cap,
          isHost: false,
          offered: offered,
          softwareLocal: swLocal,
          os: viewerOs,
        );
        final hostScreen = hdr && hostShown
            ? screenNode(host, isHost: true, os: hostOs)
            : ChainNode.notApplicable;
        final viewerScreen = hdr
            ? screenNode(viewer, isHost: false, os: viewerOs)
            : ChainNode.notApplicable;

        final hostNodes = [hostScreen, hostEncode];
        final viewerNodes = [viewerDecode, viewerScreen];
        final hostBlocked = hostNodes.any((n) => n.blocked);
        final viewerBlocked = viewerNodes.any((n) => n.blocked);
        final hostPerm = hostNodes.any((n) => n.tone == ChainTone.unsupported);
        final viewerPerm = viewerNodes.any((n) => n.tone == ChainTone.unsupported);
        final anyUnknown = [...hostNodes, ...viewerNodes]
            .any((n) => n.tone == ChainTone.unknown);
        final active = !localOnly && activeCodec == cap.codec;

        // First user-fixable node, local side first (the user is sitting here).
        final ordered = [
          for (final n in viewerNodes) (node: n, isHost: false, os: viewerOs),
          for (final n in hostNodes) (node: n, isHost: true, os: hostOs),
        ];
        final fix = ordered.where((e) => e.node.tone == ChainTone.action).firstOrNull;
        final tip = fix == null ? '' : tipFor(fix.node.reason, isHost: fix.isHost, os: fix.os);
        final openSettings = fix != null &&
            (localOnly || !fix.isHost) &&
            (fix.node.reason == ColorReasons.displayHdrOff ||
                (fix.node.reason == ColorReasons.displayNoEdr && fix.isHost));

        String verdict;
        ChainTone tone;
        String actionText(({ChainNode node, bool isHost, String os}) f) {
          final side = f.isHost ? hostSide : viewerSide;
          final text = _actionVerdict(f.node.reason, isHost: f.isHost, zh: zh);
          return localOnly ? text : (zh ? '$side$text' : '$side · $text');
        }

        if (active) {
          verdict = zh ? '当前' : 'Active';
          tone = ChainTone.ok;
        } else if (localOnly) {
          if (!hostBlocked && !viewerBlocked) {
            verdict = anyUnknown ? (zh ? '待确认' : 'Unconfirmed') : (zh ? '可用' : 'Available');
            tone = anyUnknown ? ChainTone.unknown : ChainTone.ok;
          } else if (hostShown && hostBlocked && !viewerBlocked) {
            verdict = zh ? '仅作主控' : 'Viewer only';
            tone = hostPerm ? ChainTone.unsupported : ChainTone.action;
          } else if (hostShown && viewerBlocked && !hostBlocked) {
            verdict = zh ? '仅作被控' : 'Host only';
            tone = viewerPerm ? ChainTone.unsupported : ChainTone.action;
          } else if (!hostPerm && !viewerPerm && fix != null) {
            verdict = actionText(fix);
            tone = ChainTone.action;
          } else {
            verdict = zh ? '不支持' : 'Unsupported';
            tone = ChainTone.unsupported;
          }
        } else if (!hostBlocked && !viewerBlocked) {
          verdict = anyUnknown ? (zh ? '待确认' : 'Unconfirmed') : (zh ? '可用' : 'Available');
          tone = anyUnknown ? ChainTone.unknown : ChainTone.ok;
        } else if (hostPerm || viewerPerm) {
          verdict = hostPerm && viewerPerm
              ? (zh ? '两端不支持' : 'Both unsupported')
              : hostPerm
                  ? (zh ? '远端不支持' : 'Remote unsupported')
                  : (zh ? '本机不支持' : 'Local unsupported');
          tone = ChainTone.unsupported;
        } else {
          verdict = fix != null ? actionText(fix) : (zh ? '需调整' : 'Needs setup');
          tone = ChainTone.action;
        }

        String nodeName(int i) => switch (i) {
          0 || 3 => zh ? '屏幕' : 'screen',
          1 => zh ? '编码' : 'encode',
          _ => zh ? '解码' : 'decode',
        };
        final nodes = [hostScreen, hostEncode, viewerDecode, viewerScreen];
        final parts = <String>[
          for (var i = 0; i < nodes.length; i++)
            if (nodes[i].blocked)
              zh
                  ? '${i < 2 ? hostSide : viewerSide}${nodeName(i)}：${nodes[i].label}'
                  : '${i < 2 ? hostSide : viewerSide} ${nodeName(i)}: ${nodes[i].label}',
        ];

        return CapabilityChainRow(
          capability: cap,
          title: title,
          active: active,
          hostScreen: hostScreen,
          hostEncode: hostEncode,
          viewerDecode: viewerDecode,
          viewerScreen: viewerScreen,
          verdict: verdict,
          verdictTone: tone,
          detail: parts.join(zh ? '；' : '; '),
          actionTip: tip,
          openDisplaySettings: openSettings,
        );
      }(),
  ];
}

/// Concise menu subtitle for a disabled codec or colour mode item (zero
/// redundancy with toasts; shown directly under non-clickable rows).
String shortMenuUnavailableReason({
  required VideoCapability capability,
  required bool hdrActive,
  required ColorDiagnostics? viewer,
  required ColorDiagnostics? host,
  required bool zh,
  required String fallback,
}) {
  if (capability == VideoCapability.hevc444 && hdrActive) {
    return zh ? '关闭 HDR 后可用' : 'Turn off HDR first';
  }
  final vCap = viewer?.forCapability(capability);
  final hCap = host?.forCapability(capability);

  String describe(ColorCapabilityDiag cap, bool isHost, String os) {
    final isMac = os.toLowerCase().contains('mac');
    final side = isHost ? (zh ? '远端' : 'Remote') : (zh ? '本机' : 'Local');
    return switch (cap.reason) {
      ColorReasons.softwareDecodeEnabled => zh ? '本机当前为软解' : 'Software decode active',
      ColorReasons.macosNoHw444Encode => zh ? '远端 Mac 无 4:4:4 硬编' : 'Remote Mac lacks 4:4:4 encode',
      ColorReasons.displayHdrOff => zh ? '$side未开启 HDR' : '$side HDR is off',
      ColorReasons.displayNoEdr => isHost
          ? (zh ? '远端显示器未开启 HDR' : 'Remote display HDR off')
          : (zh ? '本机屏幕不支持 HDR' : 'Screen lacks HDR / EDR'),
      ColorReasons.displayNoHdr10 => zh ? '本机屏幕不支持 HDR10' : 'Screen lacks HDR10',
      ColorReasons.virtualDisplayNoHdr => zh ? '远端虚拟屏不支持 HDR' : 'Virtual display lacks HDR',
      ColorReasons.headlessNoHdrOutput => zh ? '远端无 HDR 显示器' : 'No HDR output on remote',
      ColorReasons.osTooOld => zh ? '$side系统版本过低' : '$side OS too old',
      ColorReasons.archUnsupported => zh ? '远端 Intel Mac 不支持' : 'Intel Mac unsupported',
      ColorReasons.probeChromaSubsampled => zh ? '本机硬解驱动降采样' : 'Local decoder subsamples',
      ColorReasons.hwEncodeUnsupported => isMac
          ? (zh ? '远端 Mac 无硬编' : 'Remote Mac lacks HW encode')
          : (zh ? '远端显卡无硬编' : 'Remote GPU lacks HW encode'),
      ColorReasons.hwDecodeUnsupported || ColorReasons.dxvaUnsupported =>
        zh ? '本机无硬解' : 'No local HW decode',
      ColorReasons.noNativeSurface => zh ? '本机当前为兼容渲染' : 'Compatibility display active',
      ColorReasons.headroomUnavailable => zh ? '屏幕 HDR 亮度受限' : 'HDR headroom unavailable',
      _ => zh ? '$side不支持' : '$side unsupported',
    };
  }

  final vBlocked = vCap != null && !vCap.supported;
  final hBlocked = hCap != null && !hCap.supported;
  if (vBlocked && hBlocked) {
    return zh ? '本机与远端均不支持' : 'Unsupported on both ends';
  }
  if (vBlocked) return describe(vCap, false, viewer?.env.os ?? '');
  if (hBlocked) return describe(hCap, true, host?.env.os ?? '');
  if (viewer != null && host == null) {
    return zh ? '远端版本较旧或不支持' : 'Unsupported or older remote';
  }
  return fallback;
}

/// Localized human-readable descriptions and actionable guidance for reason codes.
String colorReasonText(String reason, {required bool zh, required bool isHost, required ColorFeature feature}) {
  final featureName = feature == ColorFeature.hevcHdr ? 'HDR10' : 'H.265 4:4:4';
  return switch (reason) {
    ColorReasons.ok => zh ? '支持 $featureName 硬件${isHost ? "编码" : "解码"}' : 'Hardware $featureName ${isHost ? "encode" : "decode"} supported',
    ColorReasons.softwareOnly => zh ? '仅支持 CPU 软件${isHost ? "编码" : "解码"}' : 'CPU software ${isHost ? "encode" : "decode"} only',
    ColorReasons.macosNoHw444Encode => zh
        ? 'macOS 系统 VideoToolbox 不提供 HEVC 4:4:4 硬件编码接口'
        : 'macOS VideoToolbox does not expose an HEVC 4:4:4 hardware encoder profile',
    ColorReasons.hwEncodeUnsupported => zh
        ? '当前显卡或驱动不支持 $featureName 硬件编码'
        : 'This GPU or driver does not support hardware $featureName encoding',
    ColorReasons.hwDecodeUnsupported => zh
        ? '当前设备不支持 $featureName 硬件解码'
        : 'This device does not support hardware $featureName decoding',
    ColorReasons.osTooOld => zh
        ? (feature == ColorFeature.hevcHdr
            ? '系统版本过低，不支持 HDR10 ${isHost ? "采集编码" : "解码显示"}'
            : '系统版本过低，不支持 H.265 4:4:4 探测/硬件链路')
        : 'OS version is too old for $featureName ${isHost ? "capture/encode" : "decode/display"}',
    ColorReasons.archUnsupported => zh
        ? '当前处理器架构不支持 HDR10 硬件编码（需 Apple Silicon）'
        : 'CPU architecture does not support HDR10 hardware encoding (Apple Silicon required)',
    ColorReasons.softwareDecodeEnabled => zh
        ? '已开启软件解码（CPU），真彩 4:4:4 与 HDR10 仅走纯硬件链路'
        : 'Software (CPU) decoding is enabled; 4:4:4 and HDR10 require hardware decoding',
    ColorReasons.displayHdrOff => zh
        ? (isHost ? '被控端显示器尚未开启系统 HDR' : '本机显示器尚未开启系统 HDR')
        : (isHost ? 'HDR is turned off on the remote display' : 'HDR is turned off on this display'),
    ColorReasons.displayNoEdr => zh
        ? (isHost
            ? '被控端当前屏幕未开启 HDR 或不支持扩展动态范围（EDR）'
            : '本机当前屏幕不支持扩展动态范围（EDR）')
        : (isHost
            ? 'HDR/EDR is turned off or unsupported on the remote display'
            : 'The current screen does not support Extended Dynamic Range (EDR)'),
    ColorReasons.displayNoHdr10 => zh
        ? '当前屏幕未声明 HDR10 显示能力'
        : 'The current display does not advertise HDR10 capability',
    ColorReasons.virtualDisplayNoHdr => zh
        ? '当前虚拟屏不支持或未开启 HDR'
        : 'The active virtual display does not support or enable HDR',
    ColorReasons.headlessNoHdrOutput => zh
        ? '当前为无物理显示器/服务模式，未检测到已开启 HDR 的输出'
        : 'Running headless or in service mode without an HDR-enabled output',
    ColorReasons.d3dUnavailable => zh
        ? '无法创建 D3D11 硬件视频设备，无法进行纯硬件编解码'
        : 'Could not create a D3D11 hardware video device',
    ColorReasons.dxvaUnsupported => zh
        ? '显卡 DXVA 未提供对应的 $featureName 硬件解码格式'
        : 'DXVA does not advertise hardware $featureName decoding for this GPU',
    ColorReasons.probeFailed => zh
        ? '$featureName 硬件能力实测探测失败'
        : 'Hardware probe failed for $featureName',
    ColorReasons.probeTimeout => zh
        ? '$featureName 硬件能力探测超时'
        : 'Hardware probe timed out for $featureName',
    ColorReasons.probeChromaSubsampled => zh
        ? '硬件解码器虽可启动，但实测将 4:4:4 色度降采样成了 4:2:0/4:2:2'
        : 'The hardware decoder opened, but output chroma was subsampled below 4:4:4',
    ColorReasons.noNativeSurface => zh
        ? '当前未启用原生硬件呈现视图，无法输出 HDR10'
        : 'Native hardware video presentation is unavailable for HDR10',
    ColorReasons.headroomUnavailable => zh
        ? '屏幕未进入高动态范围亮度状态（EDR/HDR headroom ≤ 1.0）'
        : 'Display did not activate HDR/EDR headroom (headroom ≤ 1.0)',
    ColorReasons.platformUnsupported => zh
        ? '当前平台暂不支持 $featureName 纯硬件链路'
        : 'This platform does not currently support hardware $featureName',
    _ => zh
        ? '未能确认此端 $featureName 硬件能力'
        : 'Could not confirm $featureName hardware support on this device',
  };
}

String colorReasonAction(String reason, {required String os, required bool isHost, required bool zh}) {
  final fix = actionableFixTip(reason, os: os, isHost: isHost, zh: zh);
  if (fix.isNotEmpty) return fix;
  return switch (reason) {
    ColorReasons.macosNoHw444Encode => zh
        ? '这是 macOS 系统 VideoToolbox 限制，无法通过设置开启；可改用 HDR10（Apple Silicon + macOS 15+）或普通 4:2:0。'
        : 'This is a macOS VideoToolbox hardware API limit; use HDR10 (Apple Silicon + macOS 15+) or normal 4:2:0 instead.',
    ColorReasons.archUnsupported => zh
        ? 'Intel Mac 无 HDR10 硬件编码链路，需使用搭载 Apple Silicon（M1 及以上）并升级至 macOS 15+ 的 Mac 作为被控端。'
        : 'Intel Macs lack the HDR10 host encoding path; use an Apple Silicon Mac on macOS 15+.',
    ColorReasons.probeChromaSubsampled => zh
        ? '该设备解码器驱动将 4:4:4 画面降采样输出，OpenRemote 已禁用纯硬件真彩以避免发虚或偏色；请使用普通 4:2:0。'
        : 'The decoder driver downsamples 4:4:4 output, so hardware True colour is disabled to avoid soft/shifted chroma.',
    ColorReasons.hwEncodeUnsupported => zh
        ? '请查看硬件支持列表确认该显卡是否支持；若硬件支持，请更新显卡驱动至最新版本。'
        : 'Check the hardware list to verify GPU support, or update graphics drivers.',
    ColorReasons.hwDecodeUnsupported || ColorReasons.dxvaUnsupported => zh
        ? '请查看硬件支持列表确认芯片是否支持；若硬件支持，请更新系统或显卡驱动。'
        : 'Check the hardware list to verify chip/GPU support, or update OS/drivers.',
    _ => '',
  };
}

String displayHdrStateLabel(String state, {required bool zh}) => switch (state) {
  'enabled' => zh ? '已开启 HDR / EDR' : 'HDR / EDR enabled',
  'disabled' => zh ? '支持但未开启' : 'Supported, turned off',
  'unsupported' => zh ? '屏幕不支持' : 'Not supported',
  'virtual_unsupported' => zh ? '虚拟屏不支持 HDR' : 'Virtual display without HDR',
  'headless' => zh ? '无物理显示器 / 服务模式' : 'Headless / service mode',
  _ => zh ? '未知' : 'Unknown',
};

String shortAttributionHint(ColorAttribution attr, {required bool zh}) {
  if (attr.side == ColorBlockerSide.hdrConflict) {
    return zh ? '关闭 HDR 后可选择真彩 4:4:4' : 'Turn off HDR to select True colour 4:4:4';
  }
  final name = attr.feature == ColorFeature.hevcHdr ? 'HDR10' : '真彩 4:4:4';
  final nameEn = attr.feature == ColorFeature.hevcHdr ? 'HDR10' : 'True colour 4:4:4';
  String brief(ColorDiagnostics d, bool isHost) {
    final c = d.forFeature(attr.feature);
    return switch (c.reason) {
      ColorReasons.macosNoHw444Encode => zh ? 'Mac 硬编不支持 4:4:4' : 'Mac lacks HW 4:4:4 encode',
      ColorReasons.displayHdrOff => zh ? '${isHost ? "远端" : "本机"}未开 HDR' : '${isHost ? "remote" : "local"} HDR off',
      ColorReasons.virtualDisplayNoHdr => zh ? '远端虚拟屏不支持 HDR' : 'remote virtual display has no HDR',
      ColorReasons.headlessNoHdrOutput => zh ? '远端无 HDR 输出' : 'no remote HDR output',
      ColorReasons.softwareDecodeEnabled => zh ? '本机已开软解' : 'software decode enabled',
      ColorReasons.displayNoEdr => isHost
          ? (zh ? '远端屏幕未开 HDR / 无 EDR' : 'remote screen has no HDR/EDR')
          : (zh ? '本机屏幕无 EDR' : 'no EDR on this screen'),
      ColorReasons.displayNoHdr10 => zh ? '本机屏幕无 HDR10' : 'no HDR10 on this screen',
      ColorReasons.osTooOld => zh ? '${isHost ? "远端" : "本机"}系统版本过低' : '${isHost ? "remote" : "local"} OS too old',
      ColorReasons.archUnsupported => zh ? '远端非 Apple Silicon' : 'remote not Apple Silicon',
      ColorReasons.probeChromaSubsampled => zh ? '本机硬解将色度降采样' : 'local decoder subsamples chroma',
      _ => isHost
          ? (zh ? '远端不支持 $name' : 'remote lacks $nameEn')
          : (zh ? '本机不支持 $name' : 'local lacks $nameEn'),
    };
  }

  return switch (attr.side) {
    ColorBlockerSide.viewerOnly => zh ? '$name 不可用：${brief(attr.viewer!, false)}' : '$nameEn unavailable: ${brief(attr.viewer!, false)}',
    ColorBlockerSide.hostOnly => zh ? '$name 不可用：${brief(attr.host!, true)}' : '$nameEn unavailable: ${brief(attr.host!, true)}',
    ColorBlockerSide.both => zh
        ? '$name 不可用：本机与远端均不支持'
        : '$nameEn unavailable: unsupported on both ends',
    ColorBlockerSide.oldHost => zh
        ? '$name 不可用：远端版本较旧未上报原因'
        : '$nameEn unavailable: older remote did not report reason',
    ColorBlockerSide.runtimeFailed => zh
        ? '$name 切换失败，请查看当前显示器与链路状态'
        : '$nameEn switch failed; check display and stream state',
    _ => zh ? '$name 当前不可用' : '$nameEn unavailable',
  };
}

/// Concise menu/row subtitle when True Colour 4:4:4 or HDR10 is unavailable.
/// Falls back to [fallback] only when neither endpoint reported diagnostics.
String colorUnavailableDetail({
  required ColorFeature feature,
  required bool hdrActive,
  required ColorDiagnostics? viewer,
  required ColorDiagnostics? host,
  required bool zh,
  required String fallback,
}) {
  return shortMenuUnavailableReason(
    capability: feature == ColorFeature.hevcHdr
        ? VideoCapability.hevcHdr
        : VideoCapability.hevc444,
    hdrActive: hdrActive,
    viewer: viewer,
    host: host,
    zh: zh,
    fallback: fallback,
  );
}
