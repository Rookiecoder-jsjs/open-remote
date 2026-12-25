// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';

import '../../strings.dart';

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

const defaultSessionBitrate = 30000000;
const quickBitratesMbps = [2, 5, 8, 14, 30];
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

Size? readStreamResolution(Object? saved) {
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

List<Size> streamResolutionChoices(Size? screen, bool extendedSizes) {
  if (screen == null) return const [];
  return [
    for (final size in extendedSizes ? _streamLimits : _legacyStreamLimits)
      if ((screen.width < screen.height ? size.flipped : size) case final oriented
          when oriented.width <= screen.width && oriented.height <= screen.height)
        oriented,
  ];
}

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
  required int fps,
}) {
  final fixed = effectiveStreamResolution(saved, streamResolutionChoices(screen, extendedSizes));
  final size = fixed ?? RemoteStats.original;
  final portrait = screen != null && screen.width < screen.height;
  return (
    limit: extendedSizes
        ? (portrait && fixed == null ? size.flipped : size)
        : (size.width < size.height ? size.flipped : size),
    fps: fps,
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

int automaticBitrateLimit(int maxBitrate) =>
    maxBitrate < defaultSessionBitrate ? maxBitrate : defaultSessionBitrate;

const highBitratesMbps = [60, 80, 100, 150, 200, 300, 500];
const mobileBitratesMbps = [
  1,
  2,
  5,
  8,
  10,
  14,
  15,
  20,
  30,
  ...highBitratesMbps,
];

/// Where a session window connects: the account server, this device's
/// sign-in, this device's ID and either a same-account [target] device ID or
/// a cross-account 9-digit [assistTarget].
class RemoteTarget {
  const RemoteTarget({
    required this.server,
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
  final String token;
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
    this.pending = false,
    this.modes = const [],
    this.mode,
    this.encoder,
    this.capture,
    this.decoder,
    this.codec,
    this.codecPreference = 'auto',
    this.codecOptions = const {},
    this.softwareCodecs = const {},
    this.codecEncoders = const {},
    this.codecPending = false,
    this.sdrColor = 'normal',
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
  });

  /// Per-window averages; null means that stage has no valid measurement.
  final double? captureMs, encodeMs, sendMs, assembleMs, decodeMs, displayMs;
  final double? senderIntervalMs, receiveIntervalMs;
  final String? captureSource;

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
    );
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
  final String? codec;
  final String codecPreference;
  final Map<String, bool> codecOptions;

  /// The offered codecs this device decodes on the CPU.
  final Set<String> softwareCodecs;

  /// The remote's encoder backends for each codec; empty for older hosts.
  final Map<String, List<String>> codecEncoders;
  final bool codecPending;
  final String sdrColor;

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

  /// What the codec menu lists: every way the remote can encode, or for older
  /// hosts the known codecs.
  List<String> get codecMenuChoices => codecEncoders.isEmpty
      ? videoCodecChoices
      : [
          'auto',
          for (final codec in videoCodecChoices) ...[
            // Alone when chosen without an encoder: that part is automatic.
            if (codecOptions.containsKey(codec) &&
                (codecPreference == codec || (codecEncoders[codec] ?? const []).isEmpty))
              codec,
            for (final backend in codecEncoders[codec] ?? const <String>[]) '$codec:$backend',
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

  /// The remote accepts resolution and frame-rate changes.
  final bool extendedSizes;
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
    bool? pending,
    List<RemoteDisplayMode>? modes,
    String? mode,
    String? encoder,
    String? capture,
    String? decoder,
    String? codec,
    String? codecPreference,
    Map<String, bool>? codecOptions,
    Set<String>? softwareCodecs,
    Map<String, List<String>>? codecEncoders,
    bool? codecPending,
    String? sdrColor,
    bool clearDecoder = false,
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
    encoder: encoder ?? this.encoder,
    capture: capture ?? this.capture,
    decoder: clearDecoder ? null : decoder ?? this.decoder,
    codec: codec ?? this.codec,
    codecPreference: codecPreference ?? this.codecPreference,
    codecOptions: codecOptions ?? this.codecOptions,
    softwareCodecs: softwareCodecs ?? this.softwareCodecs,
    codecEncoders: codecEncoders ?? this.codecEncoders,
    codecPending: codecPending ?? this.codecPending,
    sdrColor: sdrColor ?? this.sdrColor,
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
    pending: pending ?? this.pending,
  );
}
