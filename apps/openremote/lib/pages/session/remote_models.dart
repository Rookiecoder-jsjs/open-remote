// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';

import '../../strings.dart';
import 'color_diagnostics.dart';

const sessionFrameRates = [30, 60, 90, 120, 144, 165, 240];

/// Frame rate a phone session starts with: the highest of [sessionFrameRates]
/// the display can show ([screenRefreshRate], 0 when unknown), at least 60.
int defaultSessionFrameRate(double screenRefreshRate) {
  var best = 60;
  for (final fps in sessionFrameRates) {
    if (fps > best && fps <= screenRefreshRate + 0.5) best = fps;
  }
  return best;
}

// The protocol needs a numeric starting rate even in automatic mode.
// It never represents a user-selected ceiling unless the selection is manual.
const defaultSessionBitrate = 30000000;
const minSessionBitrate = 300000;
const maxSessionBitrate = 500000000;

String bitrateMbps(int bps) => bps % 1000000 == 0
    ? (bps ~/ 1000000).toString()
    : (bps / 1000000).toString();

int? bitrateFromMbps(Object? value) {
  if (value is! num || !value.isFinite) return null;
  final bps = value * 1000000;
  if (bps < minSessionBitrate || bps > maxSessionBitrate) return null;
  return bps.round();
}

const _legacyStreamLimits = [
  Size(960, 540),
  Size(1280, 720),
  Size(1920, 1080),
  Size(2560, 1600),
  Size(3840, 2400),
];
const _streamLimits = [
  Size(960, 540),
  Size(1280, 720),
  Size(1920, 1080),
  Size(2560, 1440),
  Size(2560, 1600),
  Size(3840, 2160),
  Size(3840, 2400),
];

String resolutionLabel(Size size) =>
    '${size.width.toInt()} × ${size.height.toInt()}';

bool experimentalStreamSize(Size size) => size.longestSide > 3840;

String savedStreamResolution(Size size) => experimentalStreamSize(size)
    ? 'pixels:${size.width.toInt()}x${size.height.toInt()}'
    : resolutionLabel(size);

/// Only the new explicit pixel preference can request the old 8K sentinel.
Size? readStreamResolution(Object? saved) {
  if (saved is String && saved.startsWith('pixels:')) {
    final match = RegExp(r'^pixels:(\d{3,4})x(\d{3,4})$').firstMatch(saved);
    if (match == null) return null;
    final size = Size(double.parse(match[1]!), double.parse(match[2]!));
    return validPixelStream(size) ? size : null;
  }
  final size = switch (saved) {
    [final int width, final int height] => Size(width.toDouble(), height.toDouble()),
    final String label => _streamLimits
        .expand((size) => [size, size.flipped])
        .where((size) => resolutionLabel(size) == label)
        .firstOrNull,
    final Size size => size,
    _ => null,
  };
  return _streamLimits.contains(size) || _streamLimits.any((limit) => limit.flipped == size)
      ? size : null;
}

bool validPixelStream(Size size) =>
    experimentalStreamSize(size) && size.longestSide <= 7680 &&
    size.shortestSide >= 360 && size.shortestSide <= 4320 &&
    size.width % 2 == 0 && size.height % 2 == 0;

Map<Size, int>? readStreamModes(Object? rows) {
  if (rows is! List || rows.length > 4) return null;
  final modes = <Size, int>{};
  for (final row in rows) {
    if (row is! Map || row['width'] is! int || row['height'] is! int || row['fps'] is! int) return null;
    final size = Size((row['width'] as int).toDouble(), (row['height'] as int).toDouble());
    final fps = row['fps'] as int;
    if (modes.containsKey(size) || !validPixelStream(size) ||
        !const [15, 45, ...sessionFrameRates].contains(fps)) {
      return null;
    }
    modes[size] = fps;
  }
  return Map.unmodifiable(modes);
}

List<Map<String, int>>? writeStreamModes(Map<Size, int>? modes) => modes == null ? null : [
  for (final entry in modes.entries)
    {'width': entry.key.width.toInt(), 'height': entry.key.height.toInt(), 'fps': entry.value},
];

List<Size> streamResolutionChoices(Size? screen, bool extendedSizes, {Map<Size, int>? modes}) {
  if (screen == null) return const [];
  return [
    for (final size in extendedSizes ? _streamLimits : _legacyStreamLimits)
      if ((screen.width < screen.height ? size.flipped : size) case final oriented
          when oriented.width <= screen.width && oriented.height <= screen.height)
        oriented,
    if (extendedSizes && modes != null)
      for (final size in modes.keys)
        if (size.width <= screen.width && size.height <= screen.height) size,
  ];
}

/// A peer that did not negotiate modes gets exactly the legacy menu.
/// Show disabled rows for unavailable codecs only after a versioned answer.
List<Size> streamMenuChoices(Size? screen, RemoteStats stats) {
  final choices = streamResolutionChoices(screen, stats.extendedSizes);
  if (screen == null || !stats.extendedSizes || stats.streamModes == null ||
      !validPixelStream(screen)) {
    return choices;
  }
  for (final edge in {5120.0, 6016.0, screen.longestSide}) {
    if (edge > screen.longestSide) continue;
    final short = (edge * screen.shortestSide ~/ screen.longestSide) & ~1;
    final size = Size(edge, short.toDouble());
    if (validPixelStream(size)) choices.add(screen.width < screen.height ? size.flipped : size);
  }
  return choices;
}

enum StreamBlockReason { probing, encode, unverified }

Map<Size, StreamBlockReason> readStreamBlocks(Object? rows) {
  if (rows is! List || rows.length > 4) return const {};
  final blocks = <Size, StreamBlockReason>{};
  for (final row in rows) {
    if (row is! Map || row['width'] is! int || row['height'] is! int) continue;
    final size = Size((row['width'] as int).toDouble(), (row['height'] as int).toDouble());
    if (!validPixelStream(size)) continue;
    for (final reason in StreamBlockReason.values) {
      if (row['reason'] == reason.name) blocks[size] = reason;
    }
  }
  return Map.unmodifiable(blocks);
}

List<Map<String, Object>> writeStreamBlocks(Map<Size, StreamBlockReason> blocks) => [
  for (final entry in blocks.entries)
    {'width': entry.key.width.toInt(), 'height': entry.key.height.toInt(), 'reason': entry.value.name},
];

String? streamDisabledReason(Size size, RemoteStats stats, S s) {
  if (streamSelectable(size, stats)) return null;
  return switch (stats.streamBlocks[size]) {
    StreamBlockReason.probing => s.checkingStreamEncoder,
    StreamBlockReason.encode => s.unsupportedStreamEncoder,
    StreamBlockReason.unverified => s.unverifiedStreamEncoder,
    null => s.unsupportedStreamMode,
  };
}

bool streamSelectable(Size size, RemoteStats stats) =>
    !experimentalStreamSize(size) || stats.streamModes?.containsKey(size) == true;

Size? effectiveStreamResolution(Size? saved, List<Size> choices) {
  if (choices.contains(saved)) return saved;
  if (saved != null && choices.contains(saved.flipped)) return saved.flipped;
  return null;
}

typedef StreamFormat = ({Size limit, int fps, bool fixedSize});

StreamFormat preferredStreamFormat({
  required Size? saved,
  required Size? screen,
  required bool extendedSizes,
  Map<Size, int>? modes,
  required int fps,
}) {
  final fixed = effectiveStreamResolution(saved, streamResolutionChoices(screen, extendedSizes, modes: modes));
  final size = fixed ?? RemoteStats.original;
  final portrait = screen != null && screen.width < screen.height;
  return (
    limit: extendedSizes
        ? (portrait && fixed == null ? size.flipped : size)
        : (size.width < size.height ? size.flipped : size),
    fps: fixed != null && modes?[fixed] != null && modes![fixed]! < fps ? modes[fixed]! : fps,
    fixedSize: fixed != null,
  );
}

int streamDisplayFrameRate(int localLimit, int? remoteMilliHz) {
  if (remoteMilliHz == null || remoteMilliHz <= 0 || remoteMilliHz >= localLimit * 1000 - 500) {
    return localLimit;
  }
  return const [240, 165, 144, 120, 90, 60, 45, 30, 15]
      .firstWhere((rate) => rate * 1000 <= remoteMilliHz + 500, orElse: () => 15);
}

String streamResolutionLabel(Size? fixed, S s, {Size? current}) {
  if (fixed == null) return current == null ? s.auto : s.automaticResolution(resolutionLabel(current));
  final label = resolutionLabel(fixed);
  return current == null || current == fixed
      ? label : s.currentStreamResolution(label, resolutionLabel(current));
}

/// Decode replies using the mode sent with the request. Old hosts echo the
/// numeric start value even after accepting an automatic selection.
final class SessionBitrateRequest {
  SessionBitrateRequest(this.selected, int maximum)
    : bps = (selected ?? defaultSessionBitrate).clamp(
        minSessionBitrate,
        maximum.clamp(minSessionBitrate, maxSessionBitrate),
      );

  final int? selected;
  final int bps;
  bool get automatic => selected == null;
  int? get limit => automatic ? null : bps;

  int? confirmedLimit(Object? applied) {
    if (automatic) return null;
    if (applied is num && applied.isFinite && applied >= minSessionBitrate && applied <= bps) {
      return applied.toInt();
    }
    return bps;
  }
}

/// Where a session window connects: the account server, this device's
/// sign-in, this device's ID and either a same-account [target] device ID or
/// a cross-account 9-digit [assistTarget].
class RemoteTarget {
  const RemoteTarget({
    required this.server,
    this.resolveServer,
    required this.token,
    required this.source,
    this.target = '',
    this.assistTarget,
    this.verifyCode,
    this.useFavoriteCode = false,
    this.fromFavorite = false,
    this.saveFavoriteCode = false,
    this.mode = 'control',
    this.relayOnly = false,
    this.platform,
    this.unlockOwner,
    this.launchApp,
  });

  final String server;
  final String Function()? resolveServer;
  final String token;

  /// Latest server origin for reconnects (follows LAN bridge origin rebinds
  /// after iOS background socket reclamation).
  String get currentServer {
    final resolved = resolveServer?.call();
    return resolved != null && resolved.isNotEmpty ? resolved : server;
  }
  final String source;
  final String target;
  final String? assistTarget;
  final String? verifyCode;
  final bool useFavoriteCode;
  final bool fromFavorite;
  final bool saveFavoriteCode;

  /// 'control' or 'view'.
  final String mode;
  final bool relayOnly;

  /// The remote's system ('macos', 'windows' …), for key mapping; null:
  /// unknown.
  final String? platform;
  final QuickLaunchApp? launchApp;
  final String? unlockOwner;

  bool get isLan =>
      token.startsWith('lan:') && server.startsWith('http://127.0.0.1:');
  bool get isAssist => assistTarget != null && assistTarget!.isNotEmpty;

  /// For connection status text only. The host uses the broker's verdict.
  bool get expectsAssistPrompt =>
      isAssist && !useFavoriteCode && (verifyCode?.trim().isEmpty ?? true);

  static RemoteTarget? fromArguments(Map<String, dynamic> a) {
    final server = a['server'], token = a['token'], source = a['source'];
    final target = a['target'] as String? ?? a['device'] as String? ?? '';
    final assistTarget = a['assistTarget'] as String?;
    if (server is! String || token is! String || source is! String) return null;
    if (server.isEmpty || token.isEmpty) return null;
    final hasAssist = assistTarget != null && assistTarget.isNotEmpty;
    if (!hasAssist && target.isEmpty) return null;
    final launch = a['launchApp'];
    return RemoteTarget(
      launchApp:
          launch is Map && launch['appId'] is String && launch['name'] is String
          ? QuickLaunchApp(launch['appId'] as String, launch['name'] as String)
          : null,
      server: server,
      token: token,
      source: source,
      target: hasAssist ? '' : target,
      assistTarget: hasAssist ? assistTarget : null,
      verifyCode: a['verifyCode'] as String?,
      useFavoriteCode: a['useFavoriteCode'] == true,
      fromFavorite: a['fromFavorite'] == true || a['useFavoriteCode'] == true,
      saveFavoriteCode: a['saveFavoriteCode'] == true,
      mode: a['remoteMode'] as String? ?? 'control',
      relayOnly: a['relayOnly'] == true,
      platform: a['remotePlatform'] as String?,
      unlockOwner: a['unlockOwner'] as String?,
    );
  }

  RemoteTarget withMode(String mode) => RemoteTarget(
    server: server,
    token: token,
    source: source,
    target: target,
    assistTarget: assistTarget,
    verifyCode: verifyCode,
    useFavoriteCode: useFavoriteCode,
    fromFavorite: fromFavorite,
    mode: mode,
    relayOnly: relayOnly,
    platform: platform,
    unlockOwner: unlockOwner,
  );

  RemoteTarget withVerificationCode(String code, {required bool save}) =>
      RemoteTarget(
        server: server,
        token: token,
        source: source,
        target: target,
        assistTarget: assistTarget,
        verifyCode: code,
        fromFavorite: fromFavorite,
        saveFavoriteCode: save,
        mode: mode,
        relayOnly: relayOnly,
        platform: platform,
        unlockOwner: unlockOwner,
      );

  Map<String, Object> toArguments() => {
    'server': server,
    'token': token,
    'source': source,
    if (target.isNotEmpty) 'target': target,
    if (assistTarget != null && assistTarget!.isNotEmpty)
      'assistTarget': assistTarget!,
    if (verifyCode != null && verifyCode!.isNotEmpty) 'verifyCode': verifyCode!,
    if (useFavoriteCode) 'useFavoriteCode': true,
    if (fromFavorite) 'fromFavorite': true,
    if (saveFavoriteCode) 'saveFavoriteCode': true,
    'remoteMode': mode,
    if (relayOnly) 'relayOnly': true,
    'remotePlatform': ?platform,
    'unlockOwner': ?unlockOwner,
    if (launchApp case final app?)
      'launchApp': {'appId': app.appId, 'name': app.name},
  };
}

enum RemotePhase { switching, connecting, waiting, preparingVideo, streaming, failed, ended }

/// A resolution of the remote screen: points and pixels (twice the points
/// for HiDPI).
@immutable
class RemoteDisplayMode {
  const RemoteDisplayMode(
    this.id,
    this.width,
    this.height,
    this.pixelWidth,
    this.pixelHeight, [
    this.refreshRates = const [],
  ]);
  final String id;
  final int width, height, pixelWidth, pixelHeight;
  final List<int> refreshRates;
  Size get size => Size(width.toDouble(), height.toDouble());
  String atRefreshRate(int? rate) => rate == null ? id : '$id@$rate';

  Size get pixels => Size(pixelWidth.toDouble(), pixelHeight.toDouble());

  int? get systemScale {
    final factor = id.endsWith('@2') ? 2 : id.endsWith('@1') ? 1 : null;
    return factor != null && pixelWidth == width * factor && pixelHeight == height * factor
        ? factor * 100 : null;
  }

  bool get hiDpi => pixelWidth > width;

  static List<RemoteDisplayMode>? listFrom(Object? raw) {
    if (raw is! List) return null;
    return [
      for (final m in raw)
        if (m is Map &&
            m['id'] is String &&
            m['width'] is num &&
            m['height'] is num)
          RemoteDisplayMode(
            m['id'] as String,
            (m['width'] as num).toInt(),
            (m['height'] as num).toInt(),
            (m['pixelWidth'] as num? ?? m['width'] as num).toInt(),
            (m['pixelHeight'] as num? ?? m['height'] as num).toInt(),
            switch (m['refreshRates']) {
              final List rates => [
                for (final rate in rates)
                  if (rate is int && rate >= 1000 && rate <= 1000000) rate,
              ],
              _ => const [],
            },
          ),
    ];
  }
}

const videoCodecChoices = ['auto', 'h265', 'h264', 'av1'];
const _selectableStreams = ['h265', 'h264', 'av1', 'h265-444', 'h265-hdr'];

String videoCodecLabel(String? value, S s) => switch (value) {
  'h265' => 'H.265',
  'h264' => 'H.264',
  'av1' => 'AV1',
  'h265-444' => 'H.265 · 4:4:4',
  'h265-hdr' => 'H.265 · HDR10',
  _ => s.auto,
};

/// A "codec:way" choice, such as "h264:software", or a plain codec.
(String codec, String? way) splitVideoChoice(String choice) {
  final colon = choice.indexOf(':');
  return colon < 0 ? (choice, null) : (choice.substring(0, colon), choice.substring(colon + 1));
}

bool isVideoChoice(Object? choice) => choice is String && videoCodecChoices.contains(splitVideoChoice(choice).$1);

/// Full name of an encoder choice, for telling them apart while debugging.
String videoEncoderLabel(String choice, S s) {
  final (codec, backend) = splitVideoChoice(choice);
  final name = videoCodecLabel(codec, s);
  return switch (backend) {
    null => name,
    'software' => '$name ${s.softwareEncoding}',
    'amf' => '$name ${s.hardwareEncoding('AMF')}',
    'ffmpeg-amf' => '$name ${s.hardwareEncoding('AMF · FFmpeg')}',
    'ffmpeg-nvenc' => '$name ${s.hardwareEncoding('NVENC · FFmpeg')}',
    'ffmpeg-qsv' => '$name ${s.hardwareEncoding('QSV · FFmpeg')}',
    // AV1 has no second way to encode.
    'mft' when codec != 'av1' => '$name ${s.hardwareEncoding(s.systemEncoder)}',
    _ => '$name ${s.hardwareEncoding(null)}',
  };
}

String videoDecoderLabel(String choice, S s) {
  final (codec, way) = splitVideoChoice(choice);
  final name = videoCodecLabel(codec, s);
  return switch (way) {
    null => name,
    'software' => '$name ${s.softwareDecoding}',
    _ => '$name ${s.hardwareDecoding}',
  };
}

/// Active video presentation path for the main remote screen.
enum DisplayRenderMode {
  native,
  compatibilityFallback,
}

/// Live numbers and settings of a session, for the network popover and the
/// control centre. Null until known.
@immutable
class RemoteStats {
  const RemoteStats({
    this.since,
    this.rtt,
    this.fps,
    this.renderRates,
    this.kbps,
    this.loss,
    this.route,
    this.protocol,
    this.localType,
    this.remoteType,
    this.address,
    this.size,
    this.native,
    this.limit,
    this.targetFps,
    this.bitrate,
    this.maxBitrate = defaultSessionBitrate,
    this.formatReady = false,
    this.extendedSizes = false,
    this.streamModes,
    this.streamBlocks = const {},
    this.pending = false,
    this.modes = const [],
    this.mode,
    this.encoder,
    this.capture,
    this.decoder,
    this.displayMode,
    this.codec,
    this.codecPreference = 'auto',
    this.codecOptions = const {},
    this.softwareCodecs = const {},
    this.codecEncoders = const {},
    this.codecPending = false,
    this.sdrColor = 'normal',
    this.hostColorDiagnostics,
    this.viewerColorDiagnostics,
    this.captureMs,
    this.captureSource,
    this.encodeMs,
    this.sendMs,
    this.assembleMs,
    this.decodeMs,
    this.displayMs,
    this.senderIntervalMs,
    this.receiveIntervalMs,
    this.frameLatencyMs,
    this.frameLatencyErrorMs,
    this.frameLatencySource,
    this.frameLatencyEndpoint,
    this.displayHz,
    this.liveDisplayHz,
  });

  /// Per-window averages; null means that stage has no valid measurement.
  final double? captureMs, encodeMs, sendMs, assembleMs, decodeMs, displayMs;
  final double? senderIntervalMs, receiveIntervalMs;
  final String? captureSource;

  /// Nominal panel refresh rate and real measured VSync refresh rate (Hz).
  final double? displayHz, liveDisplayHz;

  /// Same-frame source update to native display handoff; still an estimate
  /// because cross-device clock alignment and final screen scanout are unknown.
  final double? frameLatencyMs, frameLatencyErrorMs;
  final String? frameLatencySource;
  final String? frameLatencyEndpoint;

  /// Windowed latency estimate. The three values can come from different
  /// frames, so their sum does not measure screen-to-screen latency.
  ({double? total, bool estimated, List<(String, double?)> parts})?
  get frameLatency {
    final parts = <(String, double?)>[
      ('sendInterval', senderIntervalMs),
      ('rtt', rtt?.toDouble()),
      ('receiveInterval', receiveIntervalMs),
    ];
    if (parts.every((p) => p.$2 == null)) return null;
    return (
      total:
          boundedInterval(senderIntervalMs) == null ||
              boundedInterval(receiveIntervalMs) == null ||
              rtt == null ||
              rtt! < 0 ||
              rtt! >= 10000
          ? null
          : senderIntervalMs! + receiveIntervalMs! + rtt!,
      estimated: true,
      parts: parts,
    );
  }

  /// Ignore corrupt or unavailable wire values; a real zero remains valid.
  static double? timingValue(Object? value, {bool capture = false}) {
    if (value is! num) return null;
    final ms = value.toDouble();
    return ms.isFinite && ms >= 0 && (!capture || ms < 2000) ? ms : null;
  }

  RemoteStats applyHostFrameStats(Map<String, Object?> event) => copyWith(
    clearHostFrameStats: true,
    captureMs: timingValue(event['captureMs'], capture: true),
    captureSource: timingValue(event['captureMs'], capture: true) == null
        ? null
        : switch (event['captureSource']) {
            'sck' => 'SCK',
            'dxgi' => 'DXGI',
            'wgc' => 'WGC',
            _ => null,
          },
    encodeMs: timingValue(event['encodeMs']),
    sendMs: timingValue(event['sendMs']),
    assembleMs: timingValue(event['assembleMs']),
    senderIntervalMs: event.containsKey('senderIntervalMs')
        ? boundedInterval(event['senderIntervalMs'])
        : senderIntervalMs,
  );

  RemoteStats applyLocalFrameStats(Map<String, Object?> event) {
    final ms = timingValue(event['frameLatencyMs']);
    final error = timingValue(event['frameLatencyErrorMs']);
    final source = event['frameLatencySource'];
    final endpoint = event['frameLatencyEndpoint'];
    final valid =
        ms != null &&
        ms < 10000 &&
        error != null &&
        error < 1000 &&
        (source == 's' || source == 'd' || source == 'c') &&
        (endpoint == null || endpoint == 'surface' || endpoint == 'callback');
    return copyWith(
      clearLocalFrameStats: true,
      decodeMs: timingValue(event['decodeMs']),
      displayMs: timingValue(event['displayMs']),
      receiveIntervalMs: event.containsKey('receiveIntervalMs')
          ? boundedInterval(event['receiveIntervalMs'])
          : receiveIntervalMs,
      frameLatencyMs: valid ? ms : null,
      frameLatencyErrorMs: valid ? error : null,
      frameLatencySource: valid ? source as String : null,
      frameLatencyEndpoint: valid ? endpoint as String? : null,
      displayHz: event.containsKey('displayHz')
          ? boundedHz(event['displayHz'])
          : displayHz,
      liveDisplayHz: event.containsKey('liveDisplayHz')
          ? boundedHz(event['liveDisplayHz'])
          : liveDisplayHz,
    );
  }

  static double? boundedHz(Object? value) {
    final hz = timingValue(value);
    return hz != null && hz > 0 && hz <= 1000 ? hz : null;
  }

  static double? boundedInterval(Object? value) {
    final ms = timingValue(value);
    return ms != null && ms < 10000 ? ms : null;
  }

  /// What the remote encodes and captures with ("H.264 · 硬件",
  /// "ScreenCaptureKit"); null when it did not say.
  final String? encoder, capture;

  /// What decodes the picture on this side ("D3D11 (GPU)", "CPU").
  final String? decoder;

  /// Main picture presentation path, once known (null when not applicable).
  final DisplayRenderMode? displayMode;
  final String? codec;
  final String codecPreference;
  final Map<String, bool> codecOptions;

  /// The offered codecs this device decodes on the CPU.
  final Set<String> softwareCodecs;

  /// The remote's encoder backends for each codec; empty for older hosts.
  final Map<String, List<String>> codecEncoders;
  final bool codecPending;
  final String sdrColor;
  final ColorDiagnostics? hostColorDiagnostics;
  final ColorDiagnostics? viewerColorDiagnostics;

  String get colorMode => switch (codec) {
    'h265-444' => 'rgb',
    'h265-hdr' => 'hdr',
    _ => 'normal',
  };

  bool get usesColorStream => colorMode != 'normal';

  bool canSelectCodec(String preference) =>
      !pending &&
      !codecPending &&
      codecOptions.isNotEmpty &&
      (preference == 'auto' ||
          preference == 'normal' ||
          _offered(preference));

  bool _offered(String preference) {
    final (codec, backend) = splitVideoChoice(preference);
    return codecOptions.containsKey(codec) &&
        (backend == null || (codecEncoders[codec]?.contains(backend) ?? false));
  }

  /// What the codec menu lists: always shows the full codec lineup (`auto`,
  /// `h265`, `h264`, `av1`) with concrete remote encoder backends when offered,
  /// plus unsupported codecs so users can see why they are unavailable.
  List<String> get codecMenuChoices => codecEncoders.isEmpty
      ? videoCodecChoices
      : [
          'auto',
          for (final codec in videoCodecChoices)
            if (codec != 'auto') ...[
              if (!codecOptions.containsKey(codec))
                codec
              else ...[
                if (codecPreference == codec ||
                    (codecEncoders[codec] ?? const []).isEmpty)
                  codec,
                for (final backend in codecEncoders[codec] ?? const <String>[])
                  '$codec:$backend',
              ],
            ],
        ];

  /// The remote offered codecs and [preference] is not one of them.
  bool codecUnsupported(String preference) =>
      codecOptions.isNotEmpty &&
      preference != 'auto' &&
      preference != 'normal' &&
      !_offered(preference);

  RemoteStats applyCodecEvent(Map<String, Object?> event) {
    final options = event['codecs'];
    final active = event['codec'];
    final preference = event['codecPreference'];
    final decoderCodec = switch (decoder ?? '') {
      final name when name.startsWith('H.265 4:4:4') => 'h265-444',
      final name when name.startsWith('H.265 Main 10') => 'h265-hdr',
      final name => RegExp(
        r'AV1|H\.?26[45]',
        caseSensitive: false,
      ).firstMatch(name)?.group(0)?.toLowerCase().replaceAll('.', ''),
    };
    return copyWith(
      sdrColor: active == 'h265-444'
          ? 'h265-444'
          : active is String && active != 'h265-hdr'
          ? 'normal'
          : null,
      codec: active is String && _selectableStreams.contains(active)
          ? active
          : null,
      codecPreference:
          isVideoChoice(preference)
          ? preference as String
          : null,
      codecOptions: options is List
          ? Map.unmodifiable({
              for (final item in options)
                if (item is Map && _selectableStreams.contains(item['codec']))
                  item['codec'] as String: item['hardware'] == true,
            })
          : null,
      softwareCodecs: options is List
          ? Set.unmodifiable({
              for (final item in options)
                if (item is Map && item['softwareDecode'] == true && _selectableStreams.contains(item['codec']))
                  item['codec'] as String,
            })
          : null,
      codecEncoders: options is List
          ? Map.unmodifiable({
              for (final item in options)
                if (item is Map && item['encoders'] is List && videoCodecChoices.contains(item['codec']))
                  item['codec'] as String: (item['encoders'] as List).whereType<String>().toList(),
            })
          : null,
      codecPending: event['kind'] == 'codec-options' ? null : false,
      encoder: event['encoder'] as String?,
      capture: event['capture'] as String?,
      hostColorDiagnostics: ColorDiagnostics.fromJson(event['colorDiagnostics']),
      clearDecoder:
          active is String &&
          codec != null &&
          active != codec &&
          decoderCodec != active,
    );
  }

  /// The remote screen's resolutions and the one in use.
  final List<RemoteDisplayMode> modes;
  final String? mode;

  /// When the picture first streamed.
  final DateTime? since;
  final int? rtt;
  final double? fps;
  final ({double decode, double texture})? renderRates;
  final double? kbps;
  final double? loss;

  /// 'direct' or 'relay'; [protocol] udp/tcp; candidate types host/srflx/
  /// prflx/relay.
  final String? route, protocol, localType, remoteType;
  final String? address;

  /// The encoded picture, and the remote screen's own pixels.
  final Size? size, native;

  /// Resolution box asked for (7680×4320 = original), frame rate, and the
  /// bitrate ceiling picked (null = automatic).
  final Size? limit;
  final int? targetFps;
  final int? bitrate;
  final int maxBitrate;

  bool get exceedsBitrateLimit {
    final actual = kbps;
    final limit = bitrate;
    return limit != null && limit > 0 && actual != null && actual.isFinite && actual * 1000 > limit;
  }

  /// The remote accepts resolution and frame-rate changes.
  final bool extendedSizes;
  final Map<Size, int>? streamModes;
  final Map<Size, StreamBlockReason> streamBlocks;

  RemoteStats applyStreamOptions(Map event) => copyWith(
    streamModes: readStreamModes(event['streamModes']) ?? const {},
    streamBlocks: readStreamBlocks(event['streamBlocks']),
  );
  final bool formatReady;

  /// A change is being applied.
  final bool pending;

  static const original = Size(7680, 4320);

  RemoteStats copyWith({
    DateTime? since,
    int? rtt,
    double? fps,
    ({double decode, double texture})? renderRates,
    double? kbps,
    double? loss,
    String? route,
    String? protocol,
    String? localType,
    String? remoteType,
    String? address,
    Size? size,
    Size? native,
    Size? limit,
    int? targetFps,
    int? Function()? bitrate,
    int? maxBitrate,
    bool? formatReady,
    bool? extendedSizes,
    Map<Size, int>? streamModes,
    Map<Size, StreamBlockReason>? streamBlocks,
    bool? pending,
    List<RemoteDisplayMode>? modes,
    String? mode,
    String? encoder,
    String? capture,
    String? decoder,
    DisplayRenderMode? displayMode,
    String? codec,
    String? codecPreference,
    Map<String, bool>? codecOptions,
    Set<String>? softwareCodecs,
    Map<String, List<String>>? codecEncoders,
    bool? codecPending,
    String? sdrColor,
    ColorDiagnostics? hostColorDiagnostics,
    ColorDiagnostics? viewerColorDiagnostics,
    bool clearDecoder = false,
    bool clearDisplayMode = false,
    bool clearDisplayHz = false,
    bool clearHostFrameStats = false,
    bool clearLocalFrameStats = false,
    bool clearSenderInterval = false,
    bool clearReceiveInterval = false,
    bool clearRtt = false,
    bool clearLoss = false,
    double? captureMs,
    String? captureSource,
    double? encodeMs,
    double? sendMs,
    double? assembleMs,
    double? decodeMs,
    double? displayMs,
    double? senderIntervalMs,
    double? receiveIntervalMs,
    double? frameLatencyMs,
    double? frameLatencyErrorMs,
    String? frameLatencySource,
    String? frameLatencyEndpoint,
    double? displayHz,
    double? liveDisplayHz,
  }) => RemoteStats(
    captureMs: clearHostFrameStats ? captureMs : captureMs ?? this.captureMs,
    captureSource: clearHostFrameStats
        ? captureSource
        : captureSource ?? this.captureSource,
    encodeMs: clearHostFrameStats ? encodeMs : encodeMs ?? this.encodeMs,
    sendMs: clearHostFrameStats ? sendMs : sendMs ?? this.sendMs,
    assembleMs: clearHostFrameStats
        ? assembleMs
        : assembleMs ?? this.assembleMs,
    decodeMs: clearLocalFrameStats ? decodeMs : decodeMs ?? this.decodeMs,
    displayMs: clearLocalFrameStats ? displayMs : displayMs ?? this.displayMs,
    senderIntervalMs: clearHostFrameStats || clearSenderInterval
        ? senderIntervalMs
        : senderIntervalMs ?? this.senderIntervalMs,
    receiveIntervalMs: clearLocalFrameStats || clearReceiveInterval
        ? receiveIntervalMs
        : receiveIntervalMs ?? this.receiveIntervalMs,
    frameLatencyMs: clearLocalFrameStats
        ? frameLatencyMs
        : frameLatencyMs ?? this.frameLatencyMs,
    frameLatencyErrorMs: clearLocalFrameStats
        ? frameLatencyErrorMs
        : frameLatencyErrorMs ?? this.frameLatencyErrorMs,
    frameLatencySource: clearLocalFrameStats
        ? frameLatencySource
        : frameLatencySource ?? this.frameLatencySource,
    frameLatencyEndpoint: clearLocalFrameStats
        ? frameLatencyEndpoint
        : frameLatencyEndpoint ?? this.frameLatencyEndpoint,
    displayHz: clearDisplayHz ? displayHz : displayHz ?? this.displayHz,
    liveDisplayHz: clearDisplayHz
        ? liveDisplayHz
        : liveDisplayHz ?? this.liveDisplayHz,
    encoder: encoder ?? this.encoder,
    capture: capture ?? this.capture,
    decoder: clearDecoder ? null : decoder ?? this.decoder,
    displayMode: clearDisplayMode ? null : displayMode ?? this.displayMode,
    codec: codec ?? this.codec,
    codecPreference: codecPreference ?? this.codecPreference,
    codecOptions: codecOptions ?? this.codecOptions,
    softwareCodecs: softwareCodecs ?? this.softwareCodecs,
    codecEncoders: codecEncoders ?? this.codecEncoders,
    codecPending: codecPending ?? this.codecPending,
    sdrColor: sdrColor ?? this.sdrColor,
    hostColorDiagnostics: hostColorDiagnostics ?? this.hostColorDiagnostics,
    viewerColorDiagnostics: viewerColorDiagnostics ?? this.viewerColorDiagnostics,
    modes: modes ?? this.modes,
    mode: mode ?? this.mode,
    since: since ?? this.since,
    rtt: clearRtt ? rtt : rtt ?? this.rtt,
    fps: fps ?? this.fps,
    renderRates: clearDecoder ? null : renderRates ?? this.renderRates,
    kbps: kbps ?? this.kbps,
    loss: clearLoss ? loss : loss ?? this.loss,
    route: route ?? this.route,
    protocol: protocol ?? this.protocol,
    localType: localType ?? this.localType,
    remoteType: remoteType ?? this.remoteType,
    address: address ?? this.address,
    size: size ?? this.size,
    native: native ?? this.native,
    limit: limit ?? this.limit,
    targetFps: targetFps ?? this.targetFps,
    bitrate: bitrate == null ? this.bitrate : bitrate(),
    maxBitrate: maxBitrate ?? this.maxBitrate,
    formatReady: formatReady ?? this.formatReady,
    extendedSizes: extendedSizes ?? this.extendedSizes,
    streamModes: streamModes ?? this.streamModes,
    streamBlocks: streamBlocks ?? this.streamBlocks,
    pending: pending ?? this.pending,
  );
}
