// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'color_diagnostics.dart';
import 'remote_models.dart';
import 'session_security.dart';

/// Shared panel geometry for the main and detached session views.
Widget sessionControlCenter(
  S s,
  List<ORMenuEntry> entries, {
  required double anchorX,
  required double maxHeight,
  bool submenuOnLeft = true,
  int? initialOpen,
  ValueChanged<List<Rect>>? onPanels,
  Key? key,
}) => ORCascadingMenu(
  key: key,
  onPanels: onPanels,
  entries: entries,
  width: 260,
  submenuWidth: 330,
  submenuOnLeft: submenuOnLeft,
  anchorX: anchorX,
  backLabel: s.back,
  maxHeight: maxHeight,
  initialOpen: initialOpen,
);

/// Control-centre menu tree for desktop remote sessions.
List<ORMenuEntry> controlCenterEntries(
  S s, {
  VoidCallback? onExit,
  VoidCallback? onFiles,
  bool localCursor = true,
  ValueChanged<bool>? onCursor,
  bool nativeTouch = false,
  ValueChanged<bool>? onNativeTouch,
  bool actualSize = false,
  ValueChanged<bool>? onActualSize,
  bool fullScreen = false,
  VoidCallback? onFullScreen,
  bool showNetwork = false,
  VoidCallback? onNetwork,
  bool viewOnly = false,
  VoidCallback? onViewMode,
  RemoteQualityMenu? quality,
  SessionSecurity? security,
  String? unlockLabel,
  VoidCallback? onUnlock,
  String? unlockVerificationLabel,
  bool playSound = true,
  double volume = 80,
  ValueChanged<double>? onVolumeChanged,
  ValueChanged<double>? onVolumeChangeEnd,
  VoidCallback? onToggleMute,
  bool sendShortcuts = true,
  VoidCallback? onSendShortcuts,
  VoidCallback? onConfigShortcuts,
  bool microphoneEnabled = false,
  bool microphoneStarting = false,
  String? microphoneUnavailable,
  VoidCallback? onMicrophone,
  String? microphoneInput,
  List<ORMenuEntry> microphoneInputs = const [],
  bool remoteWindows = true,
  bool sasReady = true,
  VoidCallback? onSendSas,
  List<ORMenuEntry>? displayEntries,
  VoidCallback? onOpenSingleWindow,
  String? singleWindowDetail,
  String? singleWindowBadge,
  String viewModeShortcut = '⌥⇧V',
  String fullScreenShortcut = 'fn F',
  String? pointerLockShortcut,
}) => [
      ORMenuItem(label: s.sessionDisplays, icon: Icons.desktop_windows_outlined, children: displayEntries ?? [
        ORMenuItem(label: s.currentDisplay, shortcut: s.display1),
        ORMenuItem(label: s.desktopResolution, shortcut: '2940 × 1912', children: const [
          ORMenuItem(label: '2560 × 1664'),
          ORMenuItem(label: '1920 × 1200'),
          ORMenuItem(label: '2940 × 1912', checked: true),
          ORMenuItem(label: '1280 × 832'),
        ]),
        ORMenuItem(label: s.displayRefreshRate, shortcut: '60 Hz', children: const [
          ORMenuItem(label: '60 Hz', checked: true),
        ]),
        ORMenuItem(label: s.nextScreen, icon: Icons.switch_video_outlined, shortcut: '⌥⌘N'),
      ]),
      ORMenuItem(label: s.quality, icon: Icons.tune_rounded, children: quality?.entries(s) ?? [
        ORMenuItem(label: s.streamResolution, shortcut: s.auto, children: [
          ORMenuItem(label: s.auto, checked: true),
          for (final limit in streamResolutionChoices(const Size(2560, 1440), true))
            ORMenuItem(label: resolutionLabel(limit)),
        ]),
        ORMenuItem(label: s.bitrate, shortcut: s.auto, children: [
          ORMenuItem(label: s.auto, checked: true),
          ORMenuItem(label: s.custom),
        ]),
        const ORMenuDivider(),
        ORMenuItem(label: s.videoCodec, shortcut: 'H.265'),
        ORMenuItem(label: '${s.trueColor} 4:4:4', enabled: false),
        const ORMenuItem(label: 'HDR', enabled: false),
      ]),
      ORMenuItem(label: s.window, icon: Icons.crop_square_rounded, children: [
        ORMenuItem(
          label: s.fitWindow,
          checked: !actualSize || onActualSize == null,
          onTap: onActualSize == null ? null : () => onActualSize(false),
        ),
        ORMenuItem(
          label: s.originalSize,
          checked: actualSize && onActualSize != null,
          enabled: onActualSize != null,
          onTap: onActualSize == null ? null : () => onActualSize(true),
        ),
      ]),
      if (onOpenSingleWindow != null || singleWindowDetail != null)
        ORMenuItem(
          label: s.openSingleWindow,
          icon: Icons.open_in_new_rounded,
          detail: singleWindowDetail,
          badge: singleWindowBadge,
          enabled: onOpenSingleWindow != null,
          onTap: onOpenSingleWindow,
        ),
      if (security == null) ...[
        ORMenuItem(label: s.sound, icon: Icons.volume_up_outlined, children: [
          ORMenuSlider(
            label: s.volume,
            icon: Icons.volume_up_outlined,
            mutedIcon: Icons.volume_off_outlined,
            value: playSound ? volume : 0,
            muted: !playSound || volume <= 0,
            onChanged: onVolumeChanged,
            onChangeEnd: onVolumeChangeEnd,
            onToggleMute: onToggleMute,
          ),
        ]),
        ORMenuItem(label: s.security, icon: Icons.shield_outlined, children: [
          ORMenuItem(label: s.autoUnlock, detail: s.autoUnlockHint),
          ORMenuItem(label: s.twoFactor, detail: s.twoFactorHint, enabled: false),
          const ORMenuDivider(),
          ORMenuItem(label: s.lockAfter),
          ORMenuItem(label: s.muteRunning, detail: s.muteRunningHint, checked: true),
          ORMenuItem(label: s.restoreSound, checked: true),
          const ORMenuDivider(),
          ORMenuItem(label: s.privacyModeMenu, icon: Icons.visibility_off_outlined, children: [
            ORMenuItem(label: s.off, checked: true),
            ORMenuItem(label: s.blackScreen),
            ORMenuItem(label: s.blurScreen),
          ]),
        ]),
      ] else ...security.menuEntries(
        s,
        unlockLabel: unlockLabel,
        onUnlock: onUnlock,
        unlockVerificationLabel: unlockVerificationLabel,
        playSound: playSound,
        onVolumeChanged: onVolumeChanged,
        onVolumeChangeEnd: onVolumeChangeEnd,
        onToggleMute: onToggleMute,
      ),
      ORMenuItem(label: s.peripherals, icon: Icons.mouse_outlined, children: [
        ORMenuHeader(s.keyboard),
        ORMenuItem(
          label: s.sendShortcuts,
          detail: s.sendShortcutsHint,
          checked: sendShortcuts,
          enabled: !viewOnly,
          onTap: onSendShortcuts,
        ),
        const ORMenuDivider(),
        ORMenuItem(label: s.configShortcuts, icon: Icons.keyboard_outlined, onTap: onConfigShortcuts),
        if (remoteWindows)
          ORMenuItem(
            label: s.sendCad,
            icon: Icons.keyboard_command_key_rounded,
            enabled: sasReady && !viewOnly,
            detail: sasReady ? null : s.sasNeedsService,
            onTap: onSendSas,
          ),
        const ORMenuDivider(),
        ORMenuHeader(s.mouse),
        ORMenuItem(label: s.mouseMode, icon: Icons.mouse_outlined, children: [
          ORMenuItem(
            label: s.remoteMouse,
            detail: s.remoteMouseHint,
            shortcut: pointerLockShortcut,
            checked: !localCursor,
            enabled: !viewOnly,
            onTap: onCursor == null ? null : () => onCursor(false),
          ),
          ORMenuItem(
            label: s.localMouse,
            detail: s.localMouseHint,
            checked: localCursor,
            enabled: !viewOnly,
            onTap: onCursor == null ? null : () => onCursor(true),
          ),
        ]),
        if (onNativeTouch != null)
          ORMenuItem(
            label: s.nativeMultiTouch,
            icon: Icons.touch_app_outlined,
            detail: s.desktopNativeMultiTouchHint,
            checked: nativeTouch,
            enabled: !viewOnly,
            onTap: () => onNativeTouch(!nativeTouch),
          ),
        const ORMenuDivider(),
        ORMenuHeader(s.microphone),
        ORMenuItem(
          label: microphoneStarting ? s.cancelMic : microphoneEnabled ? s.closeMic : s.openMic,
          icon: microphoneEnabled ? Icons.mic_outlined : Icons.mic_off_outlined,
          detail: microphoneUnavailable,
          enabled: onMicrophone != null,
          onTap: onMicrophone,
        ),
        if (microphoneInputs.isNotEmpty)
          ORMenuItem(label: s.micInput, detail: microphoneInput, children: microphoneInputs),
      ]),
      ORMenuItem(label: s.tools, icon: Icons.inventory_2_outlined, children: [
        ORMenuItem(label: s.fileTransfer, icon: Icons.drive_file_move_outlined, enabled: onFiles != null, onTap: onFiles),
        ORMenuItem(label: s.enableViewMode, shortcut: viewModeShortcut, checked: viewOnly, onTap: onViewMode),
      ]),
      ORMenuItem(label: s.more, icon: Icons.grid_view_rounded, children: [
        ORMenuItem(label: s.showNetwork, checked: showNetwork, onTap: onNetwork),
      ]),
      const ORMenuDivider(),
      ORMenuItem(
        label: fullScreen ? s.exitFullScreen : s.fullScreen,
        icon: fullScreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
        shortcut: fullScreenShortcut,
        onTap: onFullScreen,
      ),
      ORMenuItem(label: s.exitRemote, icon: Icons.logout_rounded, destructive: true, onTap: onExit),
    ];

/// The control centre's encoding options for a live session.
class RemoteQualityMenu {
  const RemoteQualityMenu({
    required this.stats,
    required this.onResolution,
    this.screenPixels,
    this.savedResolution,
    required this.onCodec,
    required this.onBitrate,
    this.onCustomBitrate,
    this.displayChanging = false,
    this.smooth,
    this.onSmooth,
    this.softwareDecode,
    this.onSoftwareDecode,
    this.onOpenCapabilities,
  });

  final RemoteStats stats;
  final ValueChanged<Size?> onResolution;
  final Size? screenPixels, savedResolution;
  final ValueChanged<String> onCodec;
  final ValueChanged<int?> onBitrate;
  final VoidCallback? onCustomBitrate;
  final bool displayChanging;
  final bool? smooth;
  final ValueChanged<bool>? onSmooth;
  final bool? softwareDecode;
  final ValueChanged<bool>? onSoftwareDecode;
  final VoidCallback? onOpenCapabilities;

  List<ORMenuEntry> entries(S s) {
    final busy = displayChanging || stats.pending || stats.codecPending;
    final ready = stats.formatReady && !busy;
    final choices = streamResolutionChoices(screenPixels, stats.extendedSizes, modes: stats.streamModes);
    final limit = effectiveStreamResolution(savedResolution, choices);
    final bitrate = stats.bitrate;
    final hdr = stats.colorMode == 'hdr';
    final sdr = stats.sdrColor;
    return [
      ORMenuItem(
        label: s.streamResolution,
        shortcut: streamResolutionLabel(limit, s, current: stats.size),
        enabled: ready,
        children: [
          ORMenuItem(
            label: streamResolutionLabel(null, s, current: stats.size),
            checked: limit == null,
            onTap: () => onResolution(null),
          ),
          for (final choice in streamMenuChoices(screenPixels, stats))
            ORMenuItem(
              label: resolutionLabel(choice),
              enabled: streamSelectable(choice, stats),
              checked: choice == limit,
              badge: experimentalStreamSize(choice) ? s.experimentalStreamTag : null,
              detail: streamDisabledReason(choice, stats, s),
              onTap: () => onResolution(choice),
            ),
        ],
      ),
      ORMenuItem(
        label: s.bitrate,
        shortcut: bitrate == null ? s.auto : s.bitrateLimit(bitrateMbps(bitrate)),
        enabled: !busy,
        children: [
          ORMenuItem(label: s.auto, checked: bitrate == null, onTap: () => onBitrate(null)),
          ORMenuItem(
            label: s.custom,
            checked: bitrate != null,
            onTap: onCustomBitrate,
          ),
        ],
      ),
      const ORMenuDivider(),
      ORMenuItem(
        label: s.videoCodec,
        shortcut: stats.codec == null ? null : videoCodecLabel(stats.codec, s),
        badge: stats.codecPending ? '…' : null,
        enabled: !hdr && !busy && stats.codecOptions.isNotEmpty,
        children: [
          for (final codec in stats.codecMenuChoices)
            () {
              final selectable = stats.canSelectCodec(codec);
              final unsupported = stats.codecUnsupported(codec);
              final base = splitVideoChoice(codec).$1;
              return ORMenuItem(
                label: videoEncoderLabel(codec, s),
                checked: !stats.usesColorStream && stats.codecPreference == codec,
                enabled: selectable,
                detail: unsupported
                    ? shortMenuUnavailableReason(
                        capability: VideoCapability.fromCodec(base),
                        hdrActive: hdr,
                        viewer: stats.viewerColorDiagnostics,
                        host: stats.hostColorDiagnostics,
                        zh: s.isZh,
                        fallback: s.unsupportedOnRemote,
                      )
                    : null,
                // One tag at most: decoding on the CPU matters more to the user.
                badge: unsupported
                    ? null
                    : stats.softwareCodecs.contains(base)
                    ? s.softwareDecodeTag
                    : stats.codecEncoders.isEmpty && stats.codecOptions[codec] == true
                    ? s.hardwareEncoderTag
                    : null,
                onTap: selectable ? () => onCodec(codec) : null,
              );
            }(),
        ],
      ),
      if (softwareDecode case final bool sw when onSoftwareDecode != null)
        ORMenuItem(
          label: s.localDecoding,
          shortcut: sw ? s.softwareDecodeTag : s.hardwareDecoding,
          enabled: !busy,
          children: [
            ORMenuItem(
              label: s.hardwareDecodeRecommended,
              checked: !sw,
              onTap: () => onSoftwareDecode!(false),
            ),
            ORMenuItem(
              label: s.softwareDecodeCpu,
              detail: s.softwareDecodeHint,
              checked: sw,
              onTap: () => onSoftwareDecode!(true),
            ),
          ],
        ),
      if (stats.codecOptions.isNotEmpty) ...[
        () {
          final tcActive = !hdr && sdr == 'h265-444';
          final tcAvailable =
              !hdr &&
              (tcActive
                  ? stats.canSelectCodec('normal')
                  : stats.canSelectCodec('h265-444'));
          return ORMenuItem(
            label: '${s.trueColor} 4:4:4',
            checked: tcActive,
            detail: tcAvailable
                ? null
                : colorUnavailableDetail(
                    feature: ColorFeature.hevc444,
                    hdrActive: hdr,
                    viewer: stats.viewerColorDiagnostics,
                    host: stats.hostColorDiagnostics,
                    zh: s.isZh,
                    fallback: s.trueColorUnavailable,
                  ),
            enabled: !busy && tcAvailable,
            onTap: tcAvailable
                ? () => onCodec(tcActive ? 'normal' : 'h265-444')
                : null,
          );
        }(),
        () {
          final hdrAvailable =
              hdr
                  ? stats.canSelectCodec(sdr)
                  : stats.canSelectCodec('h265-hdr');
          return ORMenuItem(
            label: 'HDR',
            checked: hdr,
            detail: hdrAvailable
                ? null
                : colorUnavailableDetail(
                    feature: ColorFeature.hevcHdr,
                    hdrActive: false,
                    viewer: stats.viewerColorDiagnostics,
                    host: stats.hostColorDiagnostics,
                    zh: s.isZh,
                    fallback: s.hdrUnavailable,
                  ),
            enabled: !busy && hdrAvailable,
            onTap: hdrAvailable ? () => onCodec(hdr ? sdr : 'h265-hdr') : null,
          );
        }(),
      ],
      if (smooth case final bool on)
        ORMenuItem(
          label: s.smoothPlayback,
          detail: s.smoothPlaybackHint,
          checked: on,
          onTap: () => onSmooth?.call(!on),
        ),
      if (onOpenCapabilities != null) ...[
        const ORMenuDivider(),
        ORMenuItem(
          label: s.codecAndDisplayCapabilities,
          onTap: onOpenCapabilities,
        ),
      ],
    ];
  }
}

/// Control-centre menu builders for [SessionSecurity].
extension SessionSecurityMenu on SessionSecurity {
  /// The control centre's 声音 and 安全 menus.
  List<ORMenuEntry> menuEntries(
    S s, {
    required bool playSound,
    String? unlockLabel,
    VoidCallback? onUnlock,
    String? unlockVerificationLabel,
    ValueChanged<double>? onVolumeChanged,
    ValueChanged<double>? onVolumeChangeEnd,
    VoidCallback? onToggleMute,
  }) {
    final live = supports != null;
    final supportsVolume = live && can('volume');
    final sliderValue = !playSound ? 0.0 : (supportsVolume ? (volume ?? 0).toDouble() : 100.0);
    return [
      ORMenuItem(label: s.sound, icon: Icons.volume_up_outlined, children: [
        ORMenuSlider(
          label: s.volume,
          icon: Icons.volume_up_outlined,
          mutedIcon: Icons.volume_off_outlined,
          value: sliderValue,
          muted: !playSound || (supportsVolume && (volume ?? 0) <= 0),
          enabled: supportsVolume,
          onChanged: supportsVolume ? onVolumeChanged : null,
          onChangeEnd: supportsVolume ? onVolumeChangeEnd : null,
          onToggleMute: onToggleMute,
        ),
      ]),
      ORMenuItem(label: s.security, icon: Icons.shield_outlined, children: [
        if (onUnlock != null)
          ORMenuItem(label: s.autoUnlock, detail: unlockLabel ?? s.autoUnlockHint, onTap: onUnlock),
        if (onUnlock != null && unlockVerificationLabel != null)
          ORMenuItem(label: s.twoFactor, detail: unlockVerificationLabel, onTap: onUnlock),
        const ORMenuDivider(),
        ORMenuItem(
          label: s.lockAfter,
          checked: autoLock,
          enabled: can('lock'),
          onTap: () => update(() => autoLock = !autoLock),
        ),
        ORMenuItem(
          label: s.muteRunning,
          detail: s.muteRunningHint,
          checked: muted,
          enabled: can('mute'),
          onTap: () => update(() => muted = !muted),
        ),
        ORMenuItem(
          label: s.restoreSound,
          checked: restoreSound,
          enabled: can('mute') || can('volume'),
          onTap: () => update(() => restoreSound = !restoreSound),
        ),
        const ORMenuDivider(),
        ORMenuItem(
          label: s.privacyModeMenu,
          icon: Icons.visibility_off_outlined,
          enabled: can('privacy'),
          detail: can('privacy') ? null : s.unsupportedOnRemote,
          children: [
            for (final (value, label) in [('off', s.off), ('black', s.blackScreen), ('blur', s.blurScreen)])
              ORMenuItem(
                label: label,
                checked: privacy == value,
                enabled: value != 'blur' || can('blur'),
                onTap: () => update(() => privacy = value),
              ),
          ],
        ),
      ]),
    ];
  }
}
