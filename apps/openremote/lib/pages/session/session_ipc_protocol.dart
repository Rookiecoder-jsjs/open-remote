// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'color_diagnostics.dart';
import 'remote_models.dart';
import 'session_multiscreen.dart';
import 'session_security.dart';

/// Current wire version for cross-window session IPC messages.
const int sessionIpcProtocolVersion = 1;

/// Role of a unified session window.
enum ViewportKind {
  main,
  display,
  appWindow;

  static ViewportKind fromWire(Object? value) => switch (value) {
    'display' => ViewportKind.display,
    'appWindow' => ViewportKind.appWindow,
    _ => ViewportKind.main,
  };
}

/// Versioned cross-window IPC message envelope (`v`, `sessionId`, `seq`, `type`, `payload`).
@immutable
class SessionIpcEnvelope {
  const SessionIpcEnvelope({
    this.version = sessionIpcProtocolVersion,
    required this.sessionId,
    required this.seq,
    required this.type,
    this.payload = const {},
    this.requestId,
  });

  final int version;
  final String sessionId;
  final int seq;
  final String type;
  final Map<String, Object?> payload;
  final String? requestId;

  Map<String, Object?> toJson() => {
    'v': version,
    'sessionId': sessionId,
    'seq': seq,
    'type': type,
    'payload': payload,
    'requestId': ?requestId,
  };

  static SessionIpcEnvelope? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final v = (raw['v'] as num?)?.toInt();
    final sessionId = raw['sessionId'];
    final seq = (raw['seq'] as num?)?.toInt();
    final type = raw['type'];
    final payload = raw['payload'];
    if (v != sessionIpcProtocolVersion ||
        sessionId is! String ||
        sessionId.isEmpty ||
        seq == null ||
        seq < 0 ||
        type is! String ||
        type.isEmpty) {
      return null;
    }
    return SessionIpcEnvelope(
      version: v!,
      sessionId: sessionId,
      seq: seq,
      type: type,
      payload: payload is Map
          ? Map<String, Object?>.unmodifiable({
              for (final entry in payload.entries)
                if (entry.key is String) entry.key as String: entry.value,
            })
          : const {},
      requestId: raw['requestId'] is String ? raw['requestId'] as String : null,
    );
  }
}

/// Per-window independent video stream metrics (merged with shared link metrics).
@immutable
class WindowStreamStats {
  const WindowStreamStats({
    this.fps,
    this.kbps,
    this.size,
    this.codec,
    this.encoder,
    this.decoder,
    this.capture,
    this.frameLatencyMs,
    this.outputFps,
    this.decodeMs,
  });

  final double? fps;
  final double? kbps;
  final Size? size;
  final String? codec;
  final String? encoder;
  final String? decoder;
  final String? capture;
  final double? frameLatencyMs;
  final double? outputFps;
  final double? decodeMs;

  /// Merges this window's own stream stats onto the session's shared link stats
  /// (`route`, `protocol`, `rtt`, `loss`, `address`, `since`, codec options, etc.).
  RemoteStats mergeWithShared(RemoteStats shared, {bool isMain = false}) {
    if (isMain) {
      return shared.copyWith(
        fps: fps ?? shared.fps,
        kbps: kbps ?? shared.kbps,
        size: size ?? shared.size,
        codec: (codec != null && codec!.isNotEmpty) ? codec : shared.codec,
        encoder: (encoder != null && encoder!.isNotEmpty) ? encoder : shared.encoder,
        decoder: (decoder != null && decoder!.isNotEmpty) ? decoder : shared.decoder,
        capture: (capture != null && capture!.isNotEmpty) ? capture : shared.capture,
        frameLatencyMs: frameLatencyMs ?? shared.frameLatencyMs,
        decodeMs: decodeMs ?? shared.decodeMs,
      );
    }
    // For child viewports, avoid displaying the main stream's sender/receive
    // interval breakdown when this viewport has its own direct frame latency
    // or independent stream metrics.
    return RemoteStats(
      since: shared.since,
      rtt: shared.rtt,
      loss: shared.loss,
      route: shared.route,
      protocol: shared.protocol,
      localType: shared.localType,
      remoteType: shared.remoteType,
      address: shared.address,
      bitrate: shared.bitrate,
      maxBitrate: shared.maxBitrate,
      formatReady: shared.formatReady,
      extendedSizes: shared.extendedSizes,
      streamModes: shared.streamModes,
      streamBlocks: shared.streamBlocks,
      pending: shared.pending,
      modes: shared.modes,
      mode: shared.mode,
      codecPreference: shared.codecPreference,
      codecOptions: shared.codecOptions,
      softwareCodecs: shared.softwareCodecs,
      codecEncoders: shared.codecEncoders,
      codecPending: shared.codecPending,
      sdrColor: shared.sdrColor,
      hostColorDiagnostics: shared.hostColorDiagnostics,
      viewerColorDiagnostics: shared.viewerColorDiagnostics,
      fps: (outputFps != null && outputFps! > 0) ? outputFps : (fps ?? shared.fps),
      kbps: kbps ?? shared.kbps,
      size: size ?? shared.size,
      native: shared.native,
      limit: shared.limit,
      targetFps: shared.targetFps,
      codec: (codec != null && codec!.isNotEmpty) ? codec : shared.codec,
      encoder: (encoder != null && encoder!.isNotEmpty) ? encoder : shared.encoder,
      decoder: (decoder != null && decoder!.isNotEmpty) ? decoder : shared.decoder,
      capture: (capture != null && capture!.isNotEmpty) ? capture : shared.capture,
      decodeMs: decodeMs,
      frameLatencyMs: frameLatencyMs ?? shared.frameLatencyMs,
      frameLatencyErrorMs: frameLatencyMs != null ? null : shared.frameLatencyErrorMs,
      frameLatencySource: frameLatencyMs != null ? null : shared.frameLatencySource,
      senderIntervalMs: frameLatencyMs != null ? null : shared.senderIntervalMs,
      receiveIntervalMs: frameLatencyMs != null ? null : shared.receiveIntervalMs,
    );
  }

  Map<String, Object?> toJson() => {
    'fps': ?fps,
    'kbps': ?kbps,
    if (size != null) 'width': size!.width,
    if (size != null) 'height': size!.height,
    if (codec != null && codec!.isNotEmpty) 'codec': codec,
    if (encoder != null && encoder!.isNotEmpty) 'encoder': encoder,
    if (decoder != null && decoder!.isNotEmpty) 'decoder': decoder,
    if (capture != null && capture!.isNotEmpty) 'capture': capture,
    'frameLatencyMs': ?frameLatencyMs,
    'outputFps': ?outputFps,
    'decodeMs': ?decodeMs,
  };

  static WindowStreamStats fromJson(Object? raw) {
    if (raw is! Map) return const WindowStreamStats();
    final w = (raw['width'] as num?)?.toDouble();
    final h = (raw['height'] as num?)?.toDouble();
    return WindowStreamStats(
      fps: (raw['fps'] as num?)?.toDouble(),
      kbps: (raw['kbps'] as num?)?.toDouble(),
      size: w != null && h != null && w > 0 && h > 0 ? Size(w, h) : null,
      codec: raw['codec'] as String?,
      encoder: raw['encoder'] as String?,
      decoder: raw['decoder'] as String?,
      capture: raw['capture'] as String?,
      frameLatencyMs: (raw['frameLatencyMs'] as num?)?.toDouble(),
      outputFps: (raw['outputFps'] as num?)?.toDouble(),
      decodeMs: (raw['decodeMs'] as num?)?.toDouble(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WindowStreamStats &&
      other.fps == fps &&
      other.kbps == kbps &&
      other.size == size &&
      other.codec == codec &&
      other.encoder == encoder &&
      other.decoder == decoder &&
      other.capture == capture &&
      other.frameLatencyMs == frameLatencyMs &&
      other.outputFps == outputFps &&
      other.decodeMs == decodeMs;

  @override
  int get hashCode => Object.hash(
    fps,
    kbps,
    size,
    codec,
    encoder,
    decoder,
    capture,
    frameLatencyMs,
    outputFps,
    decodeMs,
  );
}

/// Wire serialization helpers for [RemoteStats] (shared link + encoding settings).
Map<String, Object?> remoteStatsToJson(RemoteStats st) => {
  if (st.since != null) 'since': st.since!.millisecondsSinceEpoch,
  'rtt': ?st.rtt,
  'fps': ?st.fps,
  'kbps': ?st.kbps,
  'loss': ?st.loss,
  'route': ?st.route,
  'protocol': ?st.protocol,
  'localType': ?st.localType,
  'remoteType': ?st.remoteType,
  'address': ?st.address,
  if (st.size != null) 'sizeW': st.size!.width,
  if (st.size != null) 'sizeH': st.size!.height,
  if (st.native != null) 'nativeW': st.native!.width,
  if (st.native != null) 'nativeH': st.native!.height,
  if (st.limit != null) 'limitW': st.limit!.width,
  if (st.limit != null) 'limitH': st.limit!.height,
  'targetFps': ?st.targetFps,
  'bitrate': ?st.bitrate,
  'maxBitrate': st.maxBitrate,
  'formatReady': st.formatReady,
  'extendedSizes': st.extendedSizes,
  if (st.streamModes != null) 'streamModes': writeStreamModes(st.streamModes),
  if (st.streamBlocks.isNotEmpty) 'streamBlocks': writeStreamBlocks(st.streamBlocks),
  'pending': st.pending,
  'mode': ?st.mode,
  'encoder': ?st.encoder,
  'capture': ?st.capture,
  'decoder': ?st.decoder,
  'displayMode': ?st.displayMode?.name,
  'codec': ?st.codec,
  'codecPreference': st.codecPreference,
  'codecOptions': st.codecOptions,
  if (st.softwareCodecs.isNotEmpty) 'softwareCodecs': [...st.softwareCodecs],
  if (st.codecEncoders.isNotEmpty) 'codecEncoders': st.codecEncoders,
  'codecPending': st.codecPending,
  'sdrColor': st.sdrColor,
  if (st.hostColorDiagnostics != null)
    'hostColorDiagnostics': st.hostColorDiagnostics!.toJson(),
  if (st.viewerColorDiagnostics != null)
    'viewerColorDiagnostics': st.viewerColorDiagnostics!.toJson(),
  'captureMs': ?st.captureMs,
  'captureSource': ?st.captureSource,
  'encodeMs': ?st.encodeMs,
  'sendMs': ?st.sendMs,
  'assembleMs': ?st.assembleMs,
  'decodeMs': ?st.decodeMs,
  'displayMs': ?st.displayMs,
  'senderIntervalMs': ?st.senderIntervalMs,
  'receiveIntervalMs': ?st.receiveIntervalMs,
  'frameLatencyMs': ?st.frameLatencyMs,
  'frameLatencyErrorMs': ?st.frameLatencyErrorMs,
  'frameLatencySource': ?st.frameLatencySource,
  'frameLatencyEndpoint': ?st.frameLatencyEndpoint,
  'displayHz': ?st.displayHz,
  'liveDisplayHz': ?st.liveDisplayHz,
};

RemoteStats remoteStatsFromJson(Object? raw) {
  if (raw is! Map) return const RemoteStats();
  Size? pair(String wKey, String hKey) {
    final w = (raw[wKey] as num?)?.toDouble();
    final h = (raw[hKey] as num?)?.toDouble();
    return w != null && h != null && w > 0 && h > 0 ? Size(w, h) : null;
  }

  final rawOpts = raw['codecOptions'];
  final codecOptions = <String, bool>{
    if (rawOpts is Map)
      for (final e in rawOpts.entries)
        if (e.key is String) e.key as String: e.value == true,
  };
  final sinceMs = (raw['since'] as num?)?.toInt();
  return RemoteStats(
    since: sinceMs != null ? DateTime.fromMillisecondsSinceEpoch(sinceMs) : null,
    rtt: (raw['rtt'] as num?)?.toInt(),
    fps: (raw['fps'] as num?)?.toDouble(),
    kbps: (raw['kbps'] as num?)?.toDouble(),
    loss: (raw['loss'] as num?)?.toDouble(),
    route: raw['route'] as String?,
    protocol: raw['protocol'] as String?,
    localType: raw['localType'] as String?,
    remoteType: raw['remoteType'] as String?,
    address: raw['address'] as String?,
    size: pair('sizeW', 'sizeH'),
    native: pair('nativeW', 'nativeH'),
    limit: pair('limitW', 'limitH'),
    targetFps: (raw['targetFps'] as num?)?.toInt(),
    bitrate: (raw['bitrate'] as num?)?.toInt(),
    maxBitrate: (raw['maxBitrate'] as num?)?.toInt() ?? defaultSessionBitrate,
    formatReady: raw['formatReady'] == true,
    extendedSizes: raw['extendedSizes'] == true,
    streamModes: readStreamModes(raw['streamModes']),
    streamBlocks: readStreamBlocks(raw['streamBlocks']),
    pending: raw['pending'] == true,
    mode: raw['mode'] as String?,
    encoder: raw['encoder'] as String?,
    capture: raw['capture'] as String?,
    decoder: raw['decoder'] as String?,
    displayMode: switch (raw['displayMode']) {
      'native' => DisplayRenderMode.native,
      'compatibilityFallback' => DisplayRenderMode.compatibilityFallback,
      _ => null,
    },
    codec: raw['codec'] as String?,
    codecPreference: raw['codecPreference'] as String? ?? 'auto',
    codecOptions: Map.unmodifiable(codecOptions),
    softwareCodecs: {
      if (raw['softwareCodecs'] case final List<Object?> codecs) ...codecs.whereType<String>(),
    },
    codecEncoders: {
      if (raw['codecEncoders'] case final Map<Object?, Object?> encoders)
        for (final e in encoders.entries)
          if (e.key is String && e.value is List) e.key as String: (e.value as List).whereType<String>().toList(),
    },
    codecPending: raw['codecPending'] == true,
    sdrColor: raw['sdrColor'] as String? ?? 'normal',
    hostColorDiagnostics: ColorDiagnostics.fromJson(raw['hostColorDiagnostics']),
    viewerColorDiagnostics: ColorDiagnostics.fromJson(raw['viewerColorDiagnostics']),
    captureMs: (raw['captureMs'] as num?)?.toDouble(),
    captureSource: raw['captureSource'] as String?,
    encodeMs: (raw['encodeMs'] as num?)?.toDouble(),
    sendMs: (raw['sendMs'] as num?)?.toDouble(),
    assembleMs: (raw['assembleMs'] as num?)?.toDouble(),
    decodeMs: (raw['decodeMs'] as num?)?.toDouble(),
    displayMs: (raw['displayMs'] as num?)?.toDouble(),
    senderIntervalMs: (raw['senderIntervalMs'] as num?)?.toDouble(),
    receiveIntervalMs: (raw['receiveIntervalMs'] as num?)?.toDouble(),
    frameLatencyMs: (raw['frameLatencyMs'] as num?)?.toDouble(),
    frameLatencyErrorMs: (raw['frameLatencyErrorMs'] as num?)?.toDouble(),
    frameLatencySource: raw['frameLatencySource'] as String?,
    frameLatencyEndpoint: raw['frameLatencyEndpoint'] as String?,
    displayHz: (raw['displayHz'] as num?)?.toDouble(),
    liveDisplayHz: (raw['liveDisplayHz'] as num?)?.toDouble(),
  );
}

/// Immutable snapshot of host security/sound state for cross-window rendering.
@immutable
class SessionSecuritySnapshot {
  const SessionSecuritySnapshot({
    this.privacy = 'off',
    this.muted = true,
    this.autoLock = false,
    this.restoreSound = true,
    this.virtualDisplay = false,
    this.volume,
    this.supports,
    this.unlockApplicable = false,
    this.unlockLabel,
    this.unlockVerificationLabel,
  });

  factory SessionSecuritySnapshot.fromSecurity(
    SessionSecurity security, {
    bool unlockApplicable = false,
    String? unlockLabel,
    String? unlockVerificationLabel,
  }) => SessionSecuritySnapshot(
    privacy: security.privacy,
    muted: security.muted,
    autoLock: security.autoLock,
    restoreSound: security.restoreSound,
    virtualDisplay: security.virtualDisplay,
    volume: security.volume,
    supports: security.supports == null ? null : Set.unmodifiable(security.supports!),
    unlockApplicable: unlockApplicable,
    unlockLabel: unlockLabel,
    unlockVerificationLabel: unlockVerificationLabel,
  );

  final String privacy;
  final bool muted;
  final bool autoLock;
  final bool restoreSound;
  final bool virtualDisplay;
  final int? volume;
  final Set<String>? supports;
  final bool unlockApplicable;
  final String? unlockLabel;
  final String? unlockVerificationLabel;

  bool get needsAttention => privacy == 'off';
  bool can(String feature) => supports == null || supports!.contains(feature);

  Map<String, Object?> toWireState() => {
    'privacy': privacy,
    'lockOnEnd': autoLock,
    'muted': muted,
    'restoreSound': restoreSound,
    'virtualDisplay': virtualDisplay,
    'volume': ?volume,
    if (supports != null) 'supports': supports!.toList(),
  };

  Map<String, Object?> toJson() => {
    'privacy': privacy,
    'muted': muted,
    'autoLock': autoLock,
    'restoreSound': restoreSound,
    'virtualDisplay': virtualDisplay,
    'volume': ?volume,
    if (supports != null) 'supports': supports!.toList(),
    'unlockApplicable': unlockApplicable,
    'unlockLabel': ?unlockLabel,
    'unlockVerificationLabel': ?unlockVerificationLabel,
  };

  static SessionSecuritySnapshot fromJson(Object? raw) {
    if (raw is! Map) return const SessionSecuritySnapshot();
    final rawSupports = raw['supports'];
    return SessionSecuritySnapshot(
      privacy: raw['privacy'] as String? ?? 'off',
      muted: raw['muted'] != false,
      autoLock: raw['autoLock'] == true,
      restoreSound: raw['restoreSound'] != false,
      virtualDisplay: raw['virtualDisplay'] == true,
      volume: (raw['volume'] as num?)?.toInt(),
      supports: rawSupports is List
          ? Set.unmodifiable({
              for (final item in rawSupports)
                if (item is String) item,
            })
          : null,
      unlockApplicable: raw['unlockApplicable'] == true,
      unlockLabel: raw['unlockLabel'] as String?,
      unlockVerificationLabel: raw['unlockVerificationLabel'] as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SessionSecuritySnapshot &&
      other.privacy == privacy &&
      other.muted == muted &&
      other.autoLock == autoLock &&
      other.restoreSound == restoreSound &&
      other.virtualDisplay == virtualDisplay &&
      other.volume == volume &&
      setEquals(other.supports, supports) &&
      other.unlockApplicable == unlockApplicable &&
      other.unlockLabel == unlockLabel &&
      other.unlockVerificationLabel == unlockVerificationLabel;

  @override
  int get hashCode => Object.hash(
    privacy,
    muted,
    autoLock,
    restoreSound,
    virtualDisplay,
    volume,
    supports == null ? null : Object.hashAllUnordered(supports!),
    unlockApplicable,
    unlockLabel,
    unlockVerificationLabel,
  );
}

/// Summary of one remote display for title-bar tabs and display menus.
@immutable
class SessionDisplayItem {
  const SessionDisplayItem({
    required this.id,
    required this.label,
    this.virtual = false,
    this.canRemove = false,
    this.width = 0,
    this.height = 0,
    this.primary = false,
    this.active = false,
    this.refreshMilliHz,
    this.scale,
  });

  final String id;
  final String label;
  final bool virtual;
  final bool canRemove;
  final int width;
  final int height;
  final bool primary;
  final bool active;
  final int? refreshMilliHz;
  final int? scale;

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'virtual': virtual,
    'canRemove': canRemove,
    'width': width,
    'height': height,
    'primary': primary,
    'active': active,
    'refreshMilliHz': ?refreshMilliHz,
    'scale': ?scale,
  };

  static SessionDisplayItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final label = raw['label'];
    if (id is! String || label is! String) return null;
    return SessionDisplayItem(
      id: id,
      label: label,
      virtual: raw['virtual'] == true,
      canRemove: raw['canRemove'] == true,
      width: (raw['width'] as num?)?.toInt() ?? 0,
      height: (raw['height'] as num?)?.toInt() ?? 0,
      primary: raw['primary'] == true,
      active: raw['active'] == true,
      refreshMilliHz: (raw['refreshMilliHz'] as num?)?.toInt(),
      scale: (raw['scale'] as num?)?.toInt(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SessionDisplayItem &&
      other.id == id &&
      other.label == label &&
      other.virtual == virtual &&
      other.canRemove == canRemove &&
      other.width == width &&
      other.height == height &&
      other.primary == primary &&
      other.active == active &&
      other.refreshMilliHz == refreshMilliHz &&
      other.scale == scale;

  @override
  int get hashCode => Object.hash(
    id,
    label,
    virtual,
    canRemove,
    width,
    height,
    primary,
    active,
    refreshMilliHz,
    scale,
  );
}

/// Summary of one available microphone input device.
@immutable
class MicInputItem {
  const MicInputItem({required this.uid, required this.name});

  final String uid;
  final String name;

  Map<String, Object?> toJson() => {'uid': uid, 'name': name};

  static MicInputItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final uid = raw['uid'];
    final name = raw['name'];
    if (uid is! String || name is! String) return null;
    return MicInputItem(uid: uid, name: name);
  }

  @override
  bool operator ==(Object other) =>
      other is MicInputItem && other.uid == uid && other.name == name;

  @override
  int get hashCode => Object.hash(uid, name);
}

/// Low-frequency session-wide state shared across the main window and all child viewports.
@immutable
class SessionSharedState {
  SessionSharedState({
    this.sessionId = '',
    this.deviceName = 'WIN-OFFICE-PC',
    this.isLive = false,
    this.viewOnly = false,
    this.controlsReady = true,
    this.phase = RemotePhase.streaming,
    this.remotePlatform,
    this.canControl = true,
    this.dark,
    this.accentIndex,
    this.lang,
    this.hostProfileIndex,
    this.showNetworkOverlay = false,
    this.security = const SessionSecuritySnapshot(),
    this.displaysReady = false,
    this.displaysBusy = false,
    this.displaysCanAdd = false,
    this.displaysCapacity = 0,
    this.displaysShowProgress = false,
    this.activeDisplayId,
    this.displays = const [],
    this.multiScreenAvailable = false,
    this.multiScreenMode = MultiScreenMode.single,
    this.multiScreenChanging = false,
    this.multiScreenPending = false,
    this.multiScreenEpoch = 0,
    this.multiScreenOutsideIds = const {},
    this.multiScreenSelectedMainId,
    this.playSound = true,
    this.previewVolume = 80,
    this.micAvailable = false,
    this.micEnabled = false,
    this.micStarting = false,
    this.micInstalling = false,
    this.micInputUid,
    this.micInputs = const [],
    this.localCursor = true,
    this.hostNativeTouch = false,
    this.nativeTouch = false,
    this.actualSize = false,
    this.sendShortcuts = false,
    this.nextDisplayShortcut = '',
    this.viewModeShortcut = '⌥⇧V',
    this.fullScreenShortcut = 'fn F',
    this.pointerLockShortcut = '⌃⌥↩',
    this.preferredBitrate,
    this.preferredStreamLimit,
    this.smooth = true,
    this.softwareDecode = false,
    this.remoteWindowsAvailable = false,
    this.openWindowCount = 0,
    this.canOpenFiles = false,
    this.sharedStats = const RemoteStats(),
    DateTime? since,
  }) : since = since ?? DateTime.fromMillisecondsSinceEpoch(0);

  final String sessionId;
  final String deviceName;
  final bool isLive;
  final bool viewOnly;
  final bool controlsReady;
  final RemotePhase phase;
  final String? remotePlatform;
  final bool canControl;

  // Appearance
  final bool? dark;
  final int? accentIndex;
  final String? lang;
  final int? hostProfileIndex;

  /// Global network overlay visibility toggle shared across all windows of this session.
  final bool showNetworkOverlay;

  final SessionSecuritySnapshot security;

  // Displays & multi-screen
  final bool displaysReady;
  final bool displaysBusy;
  final bool displaysCanAdd;
  final int displaysCapacity;
  final bool displaysShowProgress;
  final String? activeDisplayId;
  final List<SessionDisplayItem> displays;
  final bool multiScreenAvailable;
  final MultiScreenMode multiScreenMode;
  final bool multiScreenChanging;
  final bool multiScreenPending;
  final int multiScreenEpoch;
  final Set<String> multiScreenOutsideIds;
  final String? multiScreenSelectedMainId;

  // Audio & microphone
  final bool playSound;
  final double previewVolume;
  final bool micAvailable;
  final bool micEnabled;
  final bool micStarting;
  final bool micInstalling;
  final String? micInputUid;
  final List<MicInputItem> micInputs;

  // Input / shortcuts / quality / remote windows / files
  final bool localCursor;
  final bool hostNativeTouch;
  final bool nativeTouch;

  /// One remote pixel on one of this screen's, instead of fitting the window.
  final bool actualSize;
  final bool sendShortcuts;
  final String nextDisplayShortcut;
  final String viewModeShortcut;
  final String fullScreenShortcut;
  final String pointerLockShortcut;
  final int? preferredBitrate;
  final Size? preferredStreamLimit;
  final bool smooth;
  final bool softwareDecode;
  final bool remoteWindowsAvailable;
  final int openWindowCount;
  final bool canOpenFiles;

  // Link-level shared stats
  final RemoteStats sharedStats;
  final DateTime since;

  bool get canToggleMic =>
      micAvailable &&
      !viewOnly &&
      (phase == RemotePhase.streaming || micEnabled || micStarting);

  bool get isSplit => multiScreenMode == MultiScreenMode.split && multiScreenEpoch > 0;

  SessionSharedState copyWith({
    String? sessionId,
    String? deviceName,
    bool? isLive,
    bool? viewOnly,
    bool? controlsReady,
    RemotePhase? phase,
    String? remotePlatform,
    bool? canControl,
    bool? dark,
    int? accentIndex,
    String? lang,
    int? hostProfileIndex,
    bool? showNetworkOverlay,
    SessionSecuritySnapshot? security,
    bool? displaysReady,
    bool? displaysBusy,
    bool? displaysCanAdd,
    int? displaysCapacity,
    bool? displaysShowProgress,
    String? activeDisplayId,
    List<SessionDisplayItem>? displays,
    bool? multiScreenAvailable,
    MultiScreenMode? multiScreenMode,
    bool? multiScreenChanging,
    bool? multiScreenPending,
    int? multiScreenEpoch,
    Set<String>? multiScreenOutsideIds,
    String? multiScreenSelectedMainId,
    bool? playSound,
    double? previewVolume,
    bool? micAvailable,
    bool? micEnabled,
    bool? micStarting,
    bool? micInstalling,
    String? micInputUid,
    bool clearMicInputUid = false,
    List<MicInputItem>? micInputs,
    bool? localCursor,
    bool? hostNativeTouch,
    bool? nativeTouch,
    bool? actualSize,
    bool? sendShortcuts,
    String? nextDisplayShortcut,
    String? viewModeShortcut,
    String? fullScreenShortcut,
    String? pointerLockShortcut,
    int? preferredBitrate,
    bool clearPreferredBitrate = false,
    Size? preferredStreamLimit,
    bool clearPreferredStreamLimit = false,
    bool? smooth,
    bool? softwareDecode,
    bool? remoteWindowsAvailable,
    int? openWindowCount,
    bool? canOpenFiles,
    RemoteStats? sharedStats,
    DateTime? since,
  }) => SessionSharedState(
    sessionId: sessionId ?? this.sessionId,
    deviceName: deviceName ?? this.deviceName,
    isLive: isLive ?? this.isLive,
    viewOnly: viewOnly ?? this.viewOnly,
    controlsReady: controlsReady ?? this.controlsReady,
    phase: phase ?? this.phase,
    remotePlatform: remotePlatform ?? this.remotePlatform,
    canControl: canControl ?? this.canControl,
    dark: dark ?? this.dark,
    accentIndex: accentIndex ?? this.accentIndex,
    lang: lang ?? this.lang,
    hostProfileIndex: hostProfileIndex ?? this.hostProfileIndex,
    showNetworkOverlay: showNetworkOverlay ?? this.showNetworkOverlay,
    security: security ?? this.security,
    displaysReady: displaysReady ?? this.displaysReady,
    displaysBusy: displaysBusy ?? this.displaysBusy,
    displaysCanAdd: displaysCanAdd ?? this.displaysCanAdd,
    displaysCapacity: displaysCapacity ?? this.displaysCapacity,
    displaysShowProgress: displaysShowProgress ?? this.displaysShowProgress,
    activeDisplayId: activeDisplayId ?? this.activeDisplayId,
    displays: displays ?? this.displays,
    multiScreenAvailable: multiScreenAvailable ?? this.multiScreenAvailable,
    multiScreenMode: multiScreenMode ?? this.multiScreenMode,
    multiScreenChanging: multiScreenChanging ?? this.multiScreenChanging,
    multiScreenPending: multiScreenPending ?? this.multiScreenPending,
    multiScreenEpoch: multiScreenEpoch ?? this.multiScreenEpoch,
    multiScreenOutsideIds: multiScreenOutsideIds ?? this.multiScreenOutsideIds,
    multiScreenSelectedMainId: multiScreenSelectedMainId ?? this.multiScreenSelectedMainId,
    playSound: playSound ?? this.playSound,
    previewVolume: previewVolume ?? this.previewVolume,
    micAvailable: micAvailable ?? this.micAvailable,
    micEnabled: micEnabled ?? this.micEnabled,
    micStarting: micStarting ?? this.micStarting,
    micInstalling: micInstalling ?? this.micInstalling,
    micInputUid: clearMicInputUid ? null : (micInputUid ?? this.micInputUid),
    micInputs: micInputs ?? this.micInputs,
    localCursor: localCursor ?? this.localCursor,
    hostNativeTouch: hostNativeTouch ?? this.hostNativeTouch,
    nativeTouch: nativeTouch ?? this.nativeTouch,
    actualSize: actualSize ?? this.actualSize,
    sendShortcuts: sendShortcuts ?? this.sendShortcuts,
    nextDisplayShortcut: nextDisplayShortcut ?? this.nextDisplayShortcut,
    viewModeShortcut: viewModeShortcut ?? this.viewModeShortcut,
    fullScreenShortcut: fullScreenShortcut ?? this.fullScreenShortcut,
    pointerLockShortcut: pointerLockShortcut ?? this.pointerLockShortcut,
    preferredBitrate: clearPreferredBitrate ? null : (preferredBitrate ?? this.preferredBitrate),
    preferredStreamLimit: clearPreferredStreamLimit
        ? null
        : (preferredStreamLimit ?? this.preferredStreamLimit),
    smooth: smooth ?? this.smooth,
    softwareDecode: softwareDecode ?? this.softwareDecode,
    remoteWindowsAvailable: remoteWindowsAvailable ?? this.remoteWindowsAvailable,
    openWindowCount: openWindowCount ?? this.openWindowCount,
    canOpenFiles: canOpenFiles ?? this.canOpenFiles,
    sharedStats: sharedStats ?? this.sharedStats,
    since: since ?? this.since,
  );

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'deviceName': deviceName,
    'isLive': isLive,
    'viewOnly': viewOnly,
    'controlsReady': controlsReady,
    'phase': phase.name,
    'remotePlatform': ?remotePlatform,
    'canControl': canControl,
    'dark': ?dark,
    'accentIndex': ?accentIndex,
    'lang': ?lang,
    'hostProfileIndex': ?hostProfileIndex,
    'showNetworkOverlay': showNetworkOverlay,
    'security': security.toJson(),
    'displaysReady': displaysReady,
    'displaysBusy': displaysBusy,
    'displaysCanAdd': displaysCanAdd,
    'displaysCapacity': displaysCapacity,
    'displaysShowProgress': displaysShowProgress,
    'activeDisplayId': ?activeDisplayId,
    'displays': [for (final d in displays) d.toJson()],
    'multiScreenAvailable': multiScreenAvailable,
    'multiScreenMode': multiScreenMode.name,
    'multiScreenChanging': multiScreenChanging,
    'multiScreenPending': multiScreenPending,
    'multiScreenEpoch': multiScreenEpoch,
    'multiScreenOutsideIds': multiScreenOutsideIds.toList(),
    'multiScreenSelectedMainId': ?multiScreenSelectedMainId,
    'playSound': playSound,
    'previewVolume': previewVolume,
    'micAvailable': micAvailable,
    'micEnabled': micEnabled,
    'micStarting': micStarting,
    'micInstalling': micInstalling,
    'micInputUid': ?micInputUid,
    'micInputs': [for (final m in micInputs) m.toJson()],
    'localCursor': localCursor,
    'hostNativeTouch': hostNativeTouch,
    'nativeTouch': nativeTouch,
    'actualSize': actualSize,
    'sendShortcuts': sendShortcuts,
    'nextDisplayShortcut': nextDisplayShortcut,
    'viewModeShortcut': viewModeShortcut,
    'fullScreenShortcut': fullScreenShortcut,
    'pointerLockShortcut': pointerLockShortcut,
    'preferredBitrate': ?preferredBitrate,
    if (preferredStreamLimit != null) 'preferredStreamLimitW': preferredStreamLimit!.width,
    if (preferredStreamLimit != null) 'preferredStreamLimitH': preferredStreamLimit!.height,
    'smooth': smooth,
    'softwareDecode': softwareDecode,
    'remoteWindowsAvailable': remoteWindowsAvailable,
    'openWindowCount': openWindowCount,
    'canOpenFiles': canOpenFiles,
    'sharedStats': remoteStatsToJson(sharedStats),
    'since': since.millisecondsSinceEpoch,
  };

  static SessionSharedState fromJson(Object? raw) {
    if (raw is! Map) return SessionSharedState();
    final phaseName = raw['phase'] as String?;
    final phase = RemotePhase.values.firstWhere(
      (p) => p.name == phaseName,
      orElse: () => RemotePhase.connecting,
    );
    final modeName = raw['multiScreenMode'] as String?;
    final mode = MultiScreenMode.values.firstWhere(
      (m) => m.name == modeName,
      orElse: () => MultiScreenMode.single,
    );
    final limW = (raw['preferredStreamLimitW'] as num?)?.toDouble();
    final limH = (raw['preferredStreamLimitH'] as num?)?.toDouble();
    final sinceMs = (raw['since'] as num?)?.toInt();
    return SessionSharedState(
      sessionId: raw['sessionId'] as String? ?? '',
      deviceName: raw['deviceName'] as String? ?? 'WIN-OFFICE-PC',
      isLive: raw['isLive'] == true,
      viewOnly: raw['viewOnly'] == true,
      controlsReady: raw['controlsReady'] != false,
      phase: phase,
      remotePlatform: raw['remotePlatform'] as String?,
      canControl: raw['canControl'] != false,
      dark: raw['dark'] is bool ? raw['dark'] as bool : null,
      accentIndex: (raw['accentIndex'] as num?)?.toInt(),
      lang: raw['lang'] as String?,
      hostProfileIndex: (raw['hostProfileIndex'] as num?)?.toInt(),
      showNetworkOverlay: raw['showNetworkOverlay'] == true,
      security: SessionSecuritySnapshot.fromJson(raw['security']),
      displaysReady: raw['displaysReady'] == true,
      displaysBusy: raw['displaysBusy'] == true,
      displaysCanAdd: raw['displaysCanAdd'] == true,
      displaysCapacity: (raw['displaysCapacity'] as num?)?.toInt() ?? 0,
      displaysShowProgress: raw['displaysShowProgress'] == true,
      activeDisplayId: raw['activeDisplayId'] as String?,
      displays: raw['displays'] is List
          ? List.unmodifiable([
              for (final item in raw['displays'] as List)
                ?SessionDisplayItem.fromJson(item),
            ])
          : const [],
      multiScreenAvailable: raw['multiScreenAvailable'] == true,
      multiScreenMode: mode,
      multiScreenChanging: raw['multiScreenChanging'] == true,
      multiScreenPending: raw['multiScreenPending'] == true,
      multiScreenEpoch: (raw['multiScreenEpoch'] as num?)?.toInt() ?? 0,
      multiScreenOutsideIds: raw['multiScreenOutsideIds'] is List
          ? Set.unmodifiable({
              for (final item in raw['multiScreenOutsideIds'] as List)
                if (item is String) item,
            })
          : const {},
      multiScreenSelectedMainId: raw['multiScreenSelectedMainId'] as String?,
      playSound: raw['playSound'] != false,
      previewVolume: (raw['previewVolume'] as num?)?.toDouble() ?? 80,
      micAvailable: raw['micAvailable'] == true,
      micEnabled: raw['micEnabled'] == true,
      micStarting: raw['micStarting'] == true,
      micInstalling: raw['micInstalling'] == true,
      micInputUid: raw['micInputUid'] as String?,
      micInputs: raw['micInputs'] is List
          ? List.unmodifiable([
              for (final item in raw['micInputs'] as List)
                ?MicInputItem.fromJson(item),
            ])
          : const [],
      localCursor: raw['localCursor'] != false,
      hostNativeTouch: raw['hostNativeTouch'] == true,
      nativeTouch: raw['nativeTouch'] == true,
      actualSize: raw['actualSize'] == true,
      sendShortcuts: raw['sendShortcuts'] == true,
      nextDisplayShortcut: raw['nextDisplayShortcut'] as String? ?? '',
      viewModeShortcut: raw['viewModeShortcut'] as String? ?? '⌥⇧V',
      fullScreenShortcut: raw['fullScreenShortcut'] as String? ?? 'fn F',
      pointerLockShortcut: raw['pointerLockShortcut'] as String? ?? '⌃⌥↩',
      preferredBitrate: (raw['preferredBitrate'] as num?)?.toInt(),
      preferredStreamLimit:
          limW != null && limH != null && limW > 0 && limH > 0 ? Size(limW, limH) : null,
      smooth: raw['smooth'] != false,
      softwareDecode: raw['softwareDecode'] == true,
      remoteWindowsAvailable: raw['remoteWindowsAvailable'] == true,
      openWindowCount: (raw['openWindowCount'] as num?)?.toInt() ?? 0,
      canOpenFiles: raw['canOpenFiles'] == true,
      sharedStats: remoteStatsFromJson(raw['sharedStats']),
      since: sinceMs != null ? DateTime.fromMillisecondsSinceEpoch(sinceMs) : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SessionSharedState &&
      other.sessionId == sessionId &&
      other.deviceName == deviceName &&
      other.isLive == isLive &&
      other.viewOnly == viewOnly &&
      other.controlsReady == controlsReady &&
      other.phase == phase &&
      other.remotePlatform == remotePlatform &&
      other.canControl == canControl &&
      other.dark == dark &&
      other.accentIndex == accentIndex &&
      other.lang == lang &&
      other.hostProfileIndex == hostProfileIndex &&
      other.showNetworkOverlay == showNetworkOverlay &&
      other.security == security &&
      other.displaysReady == displaysReady &&
      other.displaysBusy == displaysBusy &&
      other.displaysCanAdd == displaysCanAdd &&
      other.displaysCapacity == displaysCapacity &&
      other.displaysShowProgress == displaysShowProgress &&
      other.activeDisplayId == activeDisplayId &&
      listEquals(other.displays, displays) &&
      other.multiScreenAvailable == multiScreenAvailable &&
      other.multiScreenMode == multiScreenMode &&
      other.multiScreenChanging == multiScreenChanging &&
      other.multiScreenPending == multiScreenPending &&
      other.multiScreenEpoch == multiScreenEpoch &&
      setEquals(other.multiScreenOutsideIds, multiScreenOutsideIds) &&
      other.multiScreenSelectedMainId == multiScreenSelectedMainId &&
      other.playSound == playSound &&
      other.previewVolume == previewVolume &&
      other.micAvailable == micAvailable &&
      other.micEnabled == micEnabled &&
      other.micStarting == micStarting &&
      other.micInstalling == micInstalling &&
      other.micInputUid == micInputUid &&
      listEquals(other.micInputs, micInputs) &&
      other.localCursor == localCursor &&
      other.hostNativeTouch == hostNativeTouch &&
      other.nativeTouch == nativeTouch &&
      other.actualSize == actualSize &&
      other.sendShortcuts == sendShortcuts &&
      other.nextDisplayShortcut == nextDisplayShortcut &&
      other.viewModeShortcut == viewModeShortcut &&
      other.fullScreenShortcut == fullScreenShortcut &&
      other.pointerLockShortcut == pointerLockShortcut &&
      other.preferredBitrate == preferredBitrate &&
      other.preferredStreamLimit == preferredStreamLimit &&
      other.smooth == smooth &&
      other.softwareDecode == softwareDecode &&
      other.remoteWindowsAvailable == remoteWindowsAvailable &&
      other.openWindowCount == openWindowCount &&
      other.canOpenFiles == canOpenFiles &&
      other.sharedStats.formatReady == sharedStats.formatReady &&
      other.sharedStats.extendedSizes == sharedStats.extendedSizes &&
      other.sharedStats.pending == sharedStats.pending &&
      other.sharedStats.bitrate == sharedStats.bitrate &&
      other.sharedStats.maxBitrate == sharedStats.maxBitrate &&
      other.sharedStats.codec == sharedStats.codec &&
      other.sharedStats.codecPreference == sharedStats.codecPreference &&
      other.sharedStats.codecPending == sharedStats.codecPending &&
      other.sharedStats.sdrColor == sharedStats.sdrColor &&
      mapEquals(other.sharedStats.codecOptions, sharedStats.codecOptions) &&
      setEquals(other.sharedStats.softwareCodecs, sharedStats.softwareCodecs) &&
      other.sharedStats.hostColorDiagnostics == sharedStats.hostColorDiagnostics &&
      other.sharedStats.viewerColorDiagnostics == sharedStats.viewerColorDiagnostics &&
      other.since == since;

  @override
  int get hashCode => Object.hashAll([
    sessionId,
    deviceName,
    isLive,
    viewOnly,
    controlsReady,
    phase,
    remotePlatform,
    canControl,
    dark,
    accentIndex,
    lang,
    hostProfileIndex,
    showNetworkOverlay,
    security,
    displaysReady,
    displaysBusy,
    displaysCanAdd,
    displaysCapacity,
    displaysShowProgress,
    activeDisplayId,
    Object.hashAll(displays),
    multiScreenAvailable,
    multiScreenMode,
    multiScreenChanging,
    multiScreenPending,
    multiScreenEpoch,
    Object.hashAllUnordered(multiScreenOutsideIds),
    multiScreenSelectedMainId,
    playSound,
    previewVolume,
    micAvailable,
    micEnabled,
    micStarting,
    micInstalling,
    micInputUid,
    Object.hashAll(micInputs),
    localCursor,
    hostNativeTouch,
    nativeTouch,
    actualSize,
    sendShortcuts,
    nextDisplayShortcut,
    viewModeShortcut,
    fullScreenShortcut,
    pointerLockShortcut,
    preferredBitrate,
    preferredStreamLimit,
    smooth,
    softwareDecode,
    remoteWindowsAvailable,
    openWindowCount,
    canOpenFiles,
    sharedStats.formatReady,
    sharedStats.extendedSizes,
    sharedStats.pending,
    sharedStats.bitrate,
    sharedStats.maxBitrate,
    sharedStats.codec,
    sharedStats.codecPreference,
    sharedStats.codecPending,
    sharedStats.sdrColor,
    Object.hashAllUnordered(
      sharedStats.codecOptions.entries.map((e) => Object.hash(e.key, e.value)),
    ),
    Object.hashAllUnordered(sharedStats.softwareCodecs),
    sharedStats.hostColorDiagnostics,
    sharedStats.viewerColorDiagnostics,
    since,
  ]);
}

/// Per-window viewport state (one for `main`, one for each `display:<slot>` or `window:<slot>`).
@immutable
class WindowViewportState {
  const WindowViewportState({
    required this.viewportId,
    this.kind = ViewportKind.main,
    this.slot = 0,
    this.epoch = 0,
    this.displayId,
    this.windowId = 0,
    this.title = '',
    this.appName = '',
    this.iconKey = '',
    this.iconBytes,
    this.streamToken,
    this.textureId,
    this.stats = const RemoteStats(),
    this.streamStats = const WindowStreamStats(),
    this.minimized = false,
    this.secureDesktop = false,
    this.canFullScreen = true,
    this.remoteLogicalSize,
    this.remoteCanvasSize,
    this.contentOrigin = Offset.zero,
  });

  final String viewportId;
  final ViewportKind kind;
  final int slot;
  final int epoch;
  final String? displayId;
  final int windowId;
  final String title;
  final String appName;
  final String iconKey;
  final Uint8List? iconBytes;
  final String? streamToken;
  final int? textureId;
  final RemoteStats stats;
  final WindowStreamStats streamStats;
  final bool minimized;
  final bool secureDesktop;
  final bool canFullScreen;
  final Size? remoteLogicalSize;
  final Size? remoteCanvasSize;
  final Offset contentOrigin;

  WindowViewportState copyWith({
    String? viewportId,
    ViewportKind? kind,
    int? slot,
    int? epoch,
    String? displayId,
    int? windowId,
    String? title,
    String? appName,
    String? iconKey,
    Uint8List? iconBytes,
    String? streamToken,
    int? textureId,
    RemoteStats? stats,
    WindowStreamStats? streamStats,
    bool? minimized,
    bool? secureDesktop,
    bool? canFullScreen,
    Size? remoteLogicalSize,
    Size? remoteCanvasSize,
    Offset? contentOrigin,
  }) => WindowViewportState(
    viewportId: viewportId ?? this.viewportId,
    kind: kind ?? this.kind,
    slot: slot ?? this.slot,
    epoch: epoch ?? this.epoch,
    displayId: displayId ?? this.displayId,
    windowId: windowId ?? this.windowId,
    title: title ?? this.title,
    appName: appName ?? this.appName,
    iconKey: iconKey ?? this.iconKey,
    iconBytes: iconBytes ?? this.iconBytes,
    streamToken: streamToken ?? this.streamToken,
    textureId: textureId ?? this.textureId,
    stats: stats ?? this.stats,
    streamStats: streamStats ?? this.streamStats,
    minimized: minimized ?? this.minimized,
    secureDesktop: secureDesktop ?? this.secureDesktop,
    canFullScreen: canFullScreen ?? this.canFullScreen,
    remoteLogicalSize: remoteLogicalSize ?? this.remoteLogicalSize,
    remoteCanvasSize: remoteCanvasSize ?? this.remoteCanvasSize,
    contentOrigin: contentOrigin ?? this.contentOrigin,
  );

  Map<String, Object?> toJson({bool includeIconBytes = true}) => {
    'viewportId': viewportId,
    'kind': kind.name,
    'slot': slot,
    'epoch': epoch,
    'displayId': ?displayId,
    'windowId': windowId,
    'title': title,
    'appName': appName,
    'iconKey': iconKey,
    if (includeIconBytes && iconBytes != null && iconBytes!.isNotEmpty)
      'iconB64': base64Encode(iconBytes!),
    'streamToken': ?streamToken,
    'textureId': ?textureId,
    'stats': remoteStatsToJson(stats),
    'streamStats': streamStats.toJson(),
    'minimized': minimized,
    'secureDesktop': secureDesktop,
    'canFullScreen': canFullScreen,
    if (remoteLogicalSize != null) 'logicalW': remoteLogicalSize!.width,
    if (remoteLogicalSize != null) 'logicalH': remoteLogicalSize!.height,
    if (remoteCanvasSize != null) 'canvasW': remoteCanvasSize!.width,
    if (remoteCanvasSize != null) 'canvasH': remoteCanvasSize!.height,
    'contentX': contentOrigin.dx,
    'contentY': contentOrigin.dy,
  };

  static WindowViewportState? fromJson(Object? raw, {Uint8List? cachedIcon}) {
    if (raw is! Map) return null;
    final viewportId = raw['viewportId'];
    if (viewportId is! String || viewportId.isEmpty) return null;
    Uint8List? iconBytes = cachedIcon;
    if (raw['iconB64'] case final String b64 when b64.isNotEmpty) {
      try {
        iconBytes = base64Decode(b64);
      } catch (_) {}
    }
    Size? pair(String wKey, String hKey) {
      final w = (raw[wKey] as num?)?.toDouble();
      final h = (raw[hKey] as num?)?.toDouble();
      return w != null && h != null && w > 0 && h > 0 ? Size(w, h) : null;
    }

    return WindowViewportState(
      viewportId: viewportId,
      kind: ViewportKind.fromWire(raw['kind']),
      slot: (raw['slot'] as num?)?.toInt() ?? 0,
      epoch: (raw['epoch'] as num?)?.toInt() ?? 0,
      displayId: raw['displayId'] as String?,
      windowId: (raw['windowId'] as num?)?.toInt() ?? 0,
      title: raw['title'] as String? ?? '',
      appName: raw['appName'] as String? ?? '',
      iconKey: raw['iconKey'] as String? ?? '',
      iconBytes: iconBytes,
      streamToken: raw['streamToken'] as String?,
      textureId: (raw['textureId'] as num?)?.toInt(),
      stats: remoteStatsFromJson(raw['stats']),
      streamStats: WindowStreamStats.fromJson(raw['streamStats']),
      minimized: raw['minimized'] == true,
      secureDesktop: raw['secureDesktop'] == true,
      canFullScreen: raw['canFullScreen'] != false,
      remoteLogicalSize: pair('logicalW', 'logicalH'),
      remoteCanvasSize: pair('canvasW', 'canvasH'),
      contentOrigin: Offset(
        (raw['contentX'] as num?)?.toDouble() ?? 0,
        (raw['contentY'] as num?)?.toDouble() ?? 0,
      ),
    );
  }
}

/// Typed user/UI commands sent from any [SessionWindowShell] to [SessionCoordinator].
@immutable
class SessionCommand {
  const SessionCommand(this.name, [this.args = const {}]);

  final String name;
  final Map<String, Object?> args;

  factory SessionCommand.toggleNetworkOverlay(bool show) =>
      SessionCommand('cmd.toggleNetworkOverlay', {'show': show});

  factory SessionCommand.setViewMode(bool viewOnly) =>
      SessionCommand('cmd.setViewMode', {'viewOnly': viewOnly});

  factory SessionCommand.setLocalCursor(bool local) =>
      SessionCommand('cmd.setLocalCursor', {'local': local});

  factory SessionCommand.setNativeTouch(bool enabled) =>
      SessionCommand('cmd.setNativeTouch', {'enabled': enabled});

  factory SessionCommand.setActualSize(bool on) =>
      SessionCommand('cmd.setActualSize', {'on': on});

  factory SessionCommand.toggleSendShortcuts() =>
      const SessionCommand('cmd.toggleSendShortcuts');

  factory SessionCommand.openShortcutSettings() =>
      const SessionCommand('cmd.openShortcutSettings');

  factory SessionCommand.sendSas() => const SessionCommand('cmd.sendSas');

  factory SessionCommand.toggleMicrophone({bool installDriver = false}) =>
      SessionCommand('cmd.audio.microphone', {'installDriver': installDriver});

  factory SessionCommand.selectMicInput(String? uid) =>
      SessionCommand('cmd.audio.micInput', {'uid': uid});

  factory SessionCommand.setVolume(int level, {bool commit = false}) =>
      SessionCommand('cmd.audio.volume', {'level': level, 'commit': commit});

  factory SessionCommand.toggleSoundMute() =>
      const SessionCommand('cmd.audio.toggleMute');

  factory SessionCommand.updateSecurity({
    String? privacy,
    bool? muted,
    bool? autoLock,
    bool? restoreSound,
    int? volume,
  }) => SessionCommand('cmd.security.update', {
    'privacy': ?privacy,
    'muted': ?muted,
    'autoLock': ?autoLock,
    'restoreSound': ?restoreSound,
    'volume': ?volume,
  });

  factory SessionCommand.openUnlockDialog() =>
      const SessionCommand('cmd.security.unlock');

  factory SessionCommand.setBitrate(int? bps) =>
      SessionCommand('cmd.quality.bitrate', {'bps': bps});

  factory SessionCommand.setStreamLimit(Size? limit) => SessionCommand(
    'cmd.quality.streamLimit',
    limit == null
        ? const {'auto': true}
        : {'width': limit.width, 'height': limit.height},
  );

  factory SessionCommand.setVideoCodec(String codec) =>
      SessionCommand('cmd.quality.codec', {'codec': codec});

  factory SessionCommand.setSmooth(bool on) =>
      SessionCommand('cmd.quality.smooth', {'on': on});

  factory SessionCommand.setSoftwareDecode(bool on) =>
      SessionCommand('cmd.quality.softwareDecode', {'on': on});

  factory SessionCommand.selectDisplay(String displayId) =>
      SessionCommand('cmd.display.select', {'displayId': displayId});

  factory SessionCommand.nextDisplay() =>
      const SessionCommand('cmd.display.next');

  factory SessionCommand.addVirtualDisplay() =>
      const SessionCommand('cmd.display.addVirtual');

  factory SessionCommand.removeDisplay(String displayId) =>
      SessionCommand('cmd.display.remove', {'displayId': displayId});

  factory SessionCommand.setDisplayMode(String modeId) =>
      SessionCommand('cmd.display.mode', {'modeId': modeId});

  factory SessionCommand.setMultiScreenMode(MultiScreenMode mode) =>
      SessionCommand('cmd.multiscreen.mode', {'mode': mode.name});

  factory SessionCommand.detachDisplay(String displayId) =>
      SessionCommand('cmd.multiscreen.detach', {'displayId': displayId});

  factory SessionCommand.dockDisplay(String displayId) =>
      SessionCommand('cmd.multiscreen.dock', {'displayId': displayId});

  factory SessionCommand.openSingleWindowPicker() =>
      const SessionCommand('cmd.window.picker');

  factory SessionCommand.focusRemoteWindow(int slot, int epoch) =>
      SessionCommand('cmd.window.focus', {'slot': slot, 'epoch': epoch});

  factory SessionCommand.closeRemoteWindow(int slot, int epoch) =>
      SessionCommand('cmd.window.close', {'slot': slot, 'epoch': epoch});

  factory SessionCommand.returnWindowToFullscreen(int slot) =>
      SessionCommand('cmd.window.returnFullscreen', {'slot': slot});

  factory SessionCommand.openFiles() => const SessionCommand('cmd.files.open');

  factory SessionCommand.refreshMenuContext() =>
      const SessionCommand('cmd.menu.refresh');

  factory SessionCommand.disconnect() => const SessionCommand('cmd.disconnect');

  Map<String, Object?> toJson() => {'name': name, 'args': args};

  static SessionCommand? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    if (name is! String || name.isEmpty) return null;
    final rawArgs = raw['args'];
    return SessionCommand(
      name,
      rawArgs is Map
          ? Map<String, Object?>.unmodifiable({
              for (final e in rawArgs.entries)
                if (e.key is String) e.key as String: e.value,
            })
          : const {},
    );
  }
}
