// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../strings.dart';
import 'session/color_support_dialog.dart';
import 'session/remote_models.dart';
import 'session/remote_stats_tracker.dart';
import 'session/session_hint.dart';

Future<SharedPreferences> _freshPreferences() async {
  final prefs = await SharedPreferences.getInstance();
  // A session window can be its own process with an older copy.
  await prefs.reload();
  return prefs;
}

/// Persisted video codec and local software-decoding preferences configured
/// dynamically from the session control menu.
class VideoChoice {
  const VideoChoice._(this._key);

  /// How this device encodes when it is controlled (defaults to "auto").
  static const encoder = VideoChoice._('host.videoEncoder');

  /// Legacy combined viewer decoder key retained for backward compatibility.
  static const decoder = VideoChoice._('viewer.videoDecoder');

  static const _sessionCodecKey = 'viewer.sessionCodec';
  static const _softwareDecodeKey = 'viewer.softwareDecode';

  final String _key;

  Future<String> load() async {
    try {
      final saved = (await _freshPreferences()).getString(_key);
      if (isVideoChoice(saved)) return saved!;
    } catch (_) {}
    return 'auto';
  }

  Future<void> save(String choice) async =>
      (await SharedPreferences.getInstance()).setString(_key, choice);

  /// Loads the remembered session codec preference (`auto`, `h265`, `h264`,
  /// `av1`, or `codec:backend`). Falls back to legacy [decoder] codec if unset.
  static Future<String> loadSessionCodec() async {
    try {
      final prefs = await _freshPreferences();
      final saved = prefs.getString(_sessionCodecKey);
      if (isVideoChoice(saved)) return saved!;
      final legacy = prefs.getString(decoder._key);
      if (isVideoChoice(legacy)) {
        final (codec, _) = splitVideoChoice(legacy!);
        return codec;
      }
    } catch (_) {}
    return 'auto';
  }

  /// Remembers the user's chosen codec from the session control menu.
  /// Ignores transient colour-mode toggles (`normal`, `h265-444`, `h265-hdr`).
  static Future<void> saveSessionCodec(String preference) async {
    if (!isVideoChoice(preference)) return;
    await (await SharedPreferences.getInstance()).setString(
      _sessionCodecKey,
      preference,
    );
  }

  /// Whether local software (CPU) decoding is supported on this platform
  /// (Windows, macOS, and Android; iOS VideoToolbox has no CPU-only toggle).
  static bool get supportsSoftwareDecode =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// Decode on the CPU, for graphics drivers that garble the picture.
  static Future<bool> softwareDecode() async {
    try {
      final prefs = await _freshPreferences();
      final explicit = prefs.getBool(_softwareDecodeKey);
      if (explicit != null) return explicit;
      final legacy = prefs.getString(decoder._key);
      if (isVideoChoice(legacy)) {
        return splitVideoChoice(legacy!).$2 == 'software';
      }
    } catch (_) {}
    return false;
  }

  static Future<void> setSoftwareDecode(bool on) async {
    await (await SharedPreferences.getInstance()).setBool(
      _softwareDecodeKey,
      on,
    );
  }
}

/// Saved preferred GPU for Windows MttVDD virtual displays; "auto" when unset.
abstract final class VirtualDisplayGpuChoice {
  static const _key = 'host.virtualDisplayGpu';

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static Future<String> load() async {
    try {
      final saved = (await _freshPreferences()).getString(_key)?.trim();
      if (saved != null && saved.isNotEmpty) return saved;
    } catch (_) {}
    return 'auto';
  }

  static Future<void> save(String gpu) async {
    final normalized = gpu.trim().isEmpty ? 'auto' : gpu.trim();
    await (await SharedPreferences.getInstance()).setString(_key, normalized);
    await ORRemote.setVirtualDisplayGpu(normalized);
  }

  /// Syncs the saved GPU choice to Windows native at startup before any
  /// incoming remote session creates a virtual display.
  static Future<void> sync() async {
    if (!supported) return;
    await ORRemote.setVirtualDisplayGpu(await load());
  }
}

/// Requests the remembered session codec once per connection. A remote device
/// that lacks the codec stays on its automatic choice.
class StartupVideoCodec {
  String? _wanted, _requested, _id;
  Timer? _retry;
  int _retries = 0;

  Future<void> load() async {
    cancel();
    final saved = await VideoChoice.loadSessionCodec();
    _wanted = saved == 'auto' ? null : saved;
  }

  /// The codec to request now, or null when there is nothing to do yet.
  String? take(RemoteStats stats) {
    final wanted = _wanted;
    if (wanted == null ||
        _retry != null ||
        stats.pending ||
        stats.codecPending ||
        stats.codecOptions.isEmpty) {
      return null;
    }
    _wanted = null;
    // A colour mode carries its own codec.
    if (stats.usesColorStream || stats.codecPreference == wanted) {
      return null;
    }
    if (stats.canSelectCodec(wanted)) {
      return _requested = wanted;
    }
    // If a host-specific backend (e.g. `h265:amf`) was saved on another PC,
    // gracefully fall back to the base codec (`h265`) when supported here.
    final (baseCodec, backend) = splitVideoChoice(wanted);
    if (backend != null &&
        baseCodec != 'auto' &&
        stats.codecPreference != baseCodec &&
        stats.canSelectCodec(baseCodec)) {
      return _requested = baseCodec;
    }
    return null;
  }

  void sent(String id) => _id = id;

  /// Whether [event] is a busy reply to the startup request; [again] runs when
  /// it is time to call [take] once more.
  bool retry(Map<String, Object?> event, void Function() again) {
    if (_id == null || event['id'] != _id) return false;
    _id = null;
    if (event['kind'] != 'codec-error' ||
        _retries >= 16 ||
        !isRetryableBusyEvent(event)) {
      return false;
    }
    _retries++;
    _wanted = _requested;
    _retry = Timer(const Duration(milliseconds: 500), () {
      _retry = null;
      again();
    });
    return true;
  }

  /// Also called when the user picks a codec in the session.
  void cancel() {
    _retry?.cancel();
    _retry = null;
    _wanted = _requested = _id = null;
    _retries = 0;
  }
}

/// Tells the user when this device cannot decode the picture, or only can on
/// the CPU, and offers H.264 for this connection.
class DecodeNotice {
  String? _codecChoice;
  bool? _software;
  bool _softwareShown = false;
  VoidCallback? _remove;

  /// Also when the codec changes or the session goes away.
  void dismiss() {
    _remove?.call();
    _remove = null;
  }

  Future<void> load() async {
    dismiss();
    _codecChoice = null;
    _software = null;
    _softwareShown = false;
    _codecChoice = await VideoChoice.loadSessionCodec();
    _software = await VideoChoice.softwareDecode();
  }

  /// Once per connection, unless the user asked for H.265 or for the CPU.
  void softwareH265(BuildContext context, RemoteStats stats, VoidCallback useH264) {
    final decoder = stats.decoder ?? '';
    if (_softwareShown ||
        _codecChoice != 'auto' ||
        _software == true ||
        !decoder.startsWith('H.265') ||
        !decoder.contains('CPU') ||
        stats.codecOptions.isEmpty ||
        stats.codecPending ||
        splitVideoChoice(stats.codecPreference).$1 == 'h265') {
      return;
    }
    _softwareShown = true;
    final s = S.of(context);
    final offered = stats.codecOptions.containsKey('h264');
    _remove = showSessionHint(
      context,
      s.softwareH265Notice,
      actionLabel: offered ? s.useH264 : null,
      onAction: offered ? useH264 : null,
      hold: const Duration(seconds: 10),
    );
  }

  void failed(BuildContext context, RemoteStats stats, VoidCallback useH264) {
    final s = S.of(context);
    final offered = stats.codec != 'h264' && stats.codecOptions.containsKey('h264');
    final software =
        VideoChoice.supportsSoftwareDecode && _software != true;
    _remove = showSessionHint(
      context,
      s.decodeFailed,
      kind: SessionHintKind.error,
      tip: offered
          ? null
          : software
          ? s.decodeFailedSoftware
          : s.decodeFailedReconnect,
      actionLabel: offered ? s.useH264 : null,
      onAction: offered ? useH264 : null,
      hold: const Duration(seconds: 15),
    );
  }
}

/// Settings section for local codec & display capability detection and
/// host-level hardware video options (Windows multi-GPU virtual display GPU
/// selection; live codec & decoding choices stay in the session control menu).
class VideoSettings extends StatefulWidget {
  const VideoSettings({super.key});

  @visibleForTesting
  static void resetCacheForTest() {
    _VideoSettingsState._vddGpus = (gpus: const [], recommended: null);
  }

  @override
  State<VideoSettings> createState() => _VideoSettingsState();
}

class _VideoSettingsState extends State<VideoSettings> {
  static ({List<VirtualDisplayGpuInfo> gpus, String? recommended}) _vddGpus = (
    gpus: const [],
    recommended: null,
  );
  String _vddGpu = 'auto';
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (VirtualDisplayGpuChoice.supported) {
      unawaited(_load());
      unawaited(_detect());
    }
  }

  Future<void> _load() async {
    final vddGpu = await VirtualDisplayGpuChoice.load();
    if (!mounted) return;
    setState(() => _vddGpu = vddGpu);
  }

  Future<void> _detect() async {
    try {
      _vddGpus = await ORRemote.virtualDisplayGpus();
    } on PlatformException {
      // Keep previous GPU list.
    }
    if (mounted) setState(() {});
  }

  String _vddGpuMenuLabel(VirtualDisplayGpuInfo gpu, S s) {
    final tag = gpu.discrete
        ? s.virtualDisplayGpuDiscreteTag
        : s.virtualDisplayGpuIntegratedTag;
    return '${gpu.name}（$tag）';
  }

  Widget _vddGpuRow(BuildContext context) {
    final s = S.of(context);
    final gpus = _vddGpus.gpus;
    final recommended = _vddGpus.recommended;
    final isAuto = _vddGpu == 'auto';
    final online = isAuto ||
        gpus.any((g) => g.name.toLowerCase() == _vddGpu.toLowerCase());
    final fieldLabel = isAuto
        ? videoEncoderLabel('auto', s)
        : online
        ? _vddGpu
        : '$_vddGpu（${s.virtualDisplayGpuOffline}）';
    final subtitle = isAuto && recommended != null
        ? s.virtualDisplayGpuAutoHint(recommended)
        : s.virtualDisplayGpuHint;
    return ORListRow(
      title: s.virtualDisplayGpu,
      subtitle: subtitle,
      trailing: Builder(
        builder: (anchor) => ORSelectField(
          value: fieldLabel,
          onTap: () async {
            final selected = await showOUPopover<String>(
              anchor,
              builder: (context) => ORMenuPanel(
                width: 320,
                entries: [
                  ORMenuItem(
                    label: s.automaticRecommended,
                    checked: isAuto,
                    onTap: () => Navigator.pop(context, 'auto'),
                  ),
                  for (final gpu in gpus)
                    ORMenuItem(
                      label: _vddGpuMenuLabel(gpu, s),
                      checked: !isAuto &&
                          gpu.name.toLowerCase() == _vddGpu.toLowerCase(),
                      onTap: () => Navigator.pop(context, gpu.name),
                    ),
                ],
              ),
            );
            if (!mounted || selected == null || selected == _vddGpu) return;
            var failed = false;
            try {
              await VirtualDisplayGpuChoice.save(selected);
            } catch (_) {
              failed = true;
            }
            await _load();
            if (mounted) setState(() => _failed = failed);
          },
        ),
      ),
    );
  }

  bool get _isMobile =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android;

  Future<void> _openCapabilities(BuildContext context) async {
    final sw = VideoChoice.supportsSoftwareDecode
        ? await VideoChoice.softwareDecode()
        : false;
    if (!context.mounted) return;
    if (_isMobile) {
      await openLocalVideoCapabilitiesPage(context, softwareDecode: sw);
    } else {
      await showLocalVideoCapabilitiesDialog(context, softwareDecode: sw);
    }
  }

  Widget _capabilitiesRow(BuildContext context) {
    final s = S.of(context);
    return ORListRow(
      title: s.codecAndDisplayCapabilities,
      subtitle: s.codecAndDisplayCapabilitiesHint,
      showChevron: true,
      onTap: () => unawaited(_openCapabilities(context)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return const SizedBox.shrink();
    final s = S.of(context);
    final showVddGpu =
        VirtualDisplayGpuChoice.supported && _vddGpus.gpus.length >= 2;
    return Padding(
      padding: const EdgeInsets.only(top: ORSpace.lg),
      child: ORListGroup(
        header: s.videoGroup,
        footer: _failed ? s.saveFailed : null,
        children: [
          _capabilitiesRow(context),
          if (showVddGpu) _vddGpuRow(context),
        ],
      ),
    );
  }
}
