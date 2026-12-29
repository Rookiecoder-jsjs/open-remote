// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'remote_models.dart';
import 'session_hint.dart';
import 'stats_contrast.dart';

const _highRttMs = 150;
const _highFrameLatencyMs = 100;
const _highLossPercent = 2.0;

const sessionNetworkPreviewStats = RemoteStats(
  route: 'direct',
  protocol: 'udp',
  remoteType: 'host',
  address: '192.168.1.42',
  fps: 60,
  kbps: 8200,
  rtt: 6,
  loss: 0,
  size: Size(1920, 1080),
  codec: 'h265',
  encoder: 'H.265 Main · AMD (GPU)',
  decoder: 'H.265 · VideoToolbox (GPU)',
  captureMs: 3,
  encodeMs: 4,
  decodeMs: 5,
  senderIntervalMs: 5,
  receiveIntervalMs: 5,
);

/// 加速通道: LAN direct, P2P or relay; null until known.
String? sessionChannelLabel(S s, RemoteStats st, {bool compact = false}) {
  final private =
      st.address != null &&
      RegExp(
        r'^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|fe80:|fd|169\.254\.)',
      ).hasMatch(st.address!);
  final protocol = (st.protocol ?? 'udp').toUpperCase();
  return switch (st.route) {
    null => null,
    'relay' => compact ? '$protocol ${s.relayShort}' : s.relayRoute,
    _ when st.remoteType == 'host' && private =>
      compact ? '$protocol LAN' : s.lanDirect.replaceFirst('UDP', protocol),
    _ => compact ? '$protocol P2P' : '$protocol ${s.p2pDirect}',
  };
}

/// Human-readable label for the main picture's presentation path.
String sessionDisplayModeLabel(S s, DisplayRenderMode mode) => switch (mode) {
  DisplayRenderMode.native => s.nativeDisplayActive,
  DisplayRenderMode.compatibilityFallback => s.compatibilityDisplayFallback,
};

/// Human-readable label for the local panel refresh rate (preferring real
/// measured VSync rate over nominal screen max, and annotating nominal max when
/// the live rate has dropped below it).
String? sessionRefreshRateLabel(S s, RemoteStats st) {
  final live = st.liveDisplayHz;
  final nominal = st.displayHz;
  if (live != null) {
    final liveRounded = live.round();
    if (nominal != null && (nominal - live).abs() >= 5) {
      return '$liveRounded Hz (${s.refreshRateNominal(nominal.round())})';
    }
    return '$liveRounded Hz';
  }
  return nominal == null ? null : '${nominal.round()} Hz';
}

/// Tracks the compatibility-display fallback hint so it dismisses cleanly on
/// recovery, reconnect, or disposal without disturbing unrelated hints.
class NativeDisplayNotice {
  VoidCallback? _remove;

  void dismiss() {
    _remove?.call();
    _remove = null;
  }

  void showFallback(BuildContext context, {VoidCallback? onRetry}) {
    dismiss();
    final s = S.of(context);
    _remove = showSessionHint(
      context,
      s.nativeDisplayFallbackNotice,
      tip: onRetry != null
          ? s.nativeDisplayFallbackTip
          : s.nativeDisplayFallbackTipNoRetry,
      actionLabel: onRetry != null ? s.retry : null,
      onAction: onRetry,
      hold: const Duration(seconds: 8),
    );
  }
}

/// The optional on-picture overlay for desktop and phone sessions.
class SessionNetworkOverlay extends StatelessWidget {
  const SessionNetworkOverlay({
    super.key,
    required this.stats,
    this.showAutoQuality = false,
    this.picture,
  });

  final RemoteStats stats;
  final bool showAutoQuality;
  final GlobalKey? picture;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final fps = stats.fps;
    final kbps = stats.kbps;
    final bitrate = stats.bitrate;
    final rtt = stats.rtt;
    final frame = stats.frameLatency;
    final frameTotal = frame?.total ?? stats.frameLatencyMs;
    final frameEstimated = frame?.total != null ? frame!.estimated : false;
    final loss = stats.loss;
    final size = stats.size;
    final rate = switch (kbps) {
      null => '— Kbps',
      < 1000 => '${kbps.toStringAsFixed(1)} Kbps',
      _ => '${(kbps / 1000).toStringAsFixed(1)} Mbps',
    };
    final codec = _compactCodecs(s, stats);
    final quality = showAutoQuality && bitrate == null ? ' ${s.auto}' : '';
    final shownHz = stats.liveDisplayHz ?? stats.displayHz;
    final expectedHz = stats.targetFps == null
        ? null
        : (stats.displayHz != null
              ? math.min(stats.targetFps!.toDouble(), stats.displayHz!)
              : stats.targetFps!.toDouble());
    final refreshDropped =
        stats.liveDisplayHz != null &&
        expectedHz != null &&
        expectedHz > 60 &&
        stats.liveDisplayHz! < expectedHz - 8;
    Widget metrics(bool lightBackground) => ORStatsOverlay(
        lightBackground: lightBackground,
        since: stats.since,
        lines: [
          (
            text: sessionChannelLabel(s, stats, compact: true) ?? s.measuring,
            warning: false,
          ),
          (
            text: shownHz == null
                ? '${fps?.round() ?? '—'} fps'
                : '${fps?.round() ?? '—'}/${shownHz.round()} fps',
            warning: refreshDropped,
          ),
          (
            text: rate,
            warning: stats.exceedsBitrateLimit,
          ),
          (text: '${rtt ?? '—'} ms', warning: rtt != null && rtt >= _highRttMs),
          (
            text: s.compactFrameLatency(
              frameTotal == null
                  ? '— ms'
                  : _frameTime(frameTotal, frameEstimated),
            ),
            warning: frameTotal != null && frameTotal >= _highFrameLatencyMs,
          ),
          (
            text: '${loss?.toStringAsFixed(1) ?? '—'}% ${s.loss}',
            warning: loss != null && loss >= _highLossPercent,
          ),
          (
            text: size == null
                ? '—'
                : '${size.width.toInt()}×${size.height.toInt()}$quality',
            warning: false,
          ),
          if (codec != null) (text: codec, warning: false),
          if (stats.displayMode == DisplayRenderMode.compatibilityFallback)
            (text: s.compatibilityDisplayShort, warning: true),
        ],
      );
    return IgnorePointer(
      child: picture == null
          ? metrics(!context.or.colors.isDark)
          : StatsContrast(picture: picture!, builder: metrics),
    );
  }
}

String? _compactCodecs(S s, RemoteStats stats) {
  final encoder = stats.encoder;
  final decoder = stats.decoder;
  final raw = '${encoder ?? ''} ${decoder ?? ''}';
  final match = RegExp(r'AV1|H\.?26[45]', caseSensitive: false).firstMatch(raw);
  final codec =
      stats.codec ?? match?.group(0)?.toLowerCase().replaceAll('.', '');
  if (codec == null) return null;

  return videoCodecLabel(codec, s);
}

String _frameTime(double total, bool estimated) =>
    '${estimated ? '≈' : ''}${total.round()} ms';

String sessionFrameLatencyDetail(S s, RemoteStats st) {
  final f = st.frameLatency;
  if (f == null || (f.total == null && st.frameLatencyMs != null)) {
    return st.frameLatencyMs == null ? '—' : '${st.frameLatencyMs!.round()} ms';
  }
  final names = {
    'sendInterval': s.frameLatencySender,
    'rtt': 'RTT ',
    'receiveInterval': s.frameLatencyReceive,
  };
  final parts = f.parts
      .map((p) => '${names[p.$1]}${p.$2 == null ? '—' : p.$2!.round()}')
      .join(' ');
  final total = f.total;
  return '${total == null ? '—' : _frameTime(total, f.estimated)}\n$parts';
}

Color sessionSignalColor(
  ORColors c,
  RemoteStats stats, {
  required bool isLive,
}) {
  if (!isLive) return c.online;
  final rtt = stats.rtt;
  if (rtt == null) return c.textTertiary;
  return rtt < 60 ? c.online : (rtt < _highRttMs ? c.warning : c.danger);
}

void showSessionNetworkPopover(
  BuildContext anchor, {
  required bool isLive,
  required ValueListenable<RemoteStats> stats,
}) {
  showOUPopover<void>(
    anchor,
    alignRight: false,
    builder: (context) {
      final s = S.of(context);
      final c = context.or.colors;
      if (!isLive) {
        return _NetworkCard(
          signal: c.online,
          latency: '${s.latency}：6 ms',
          stats: [
            (s.frameRate, '60 fps'),
            (s.bandwidth, '8.2 Mbps'),
            (s.loss, '0.0%'),
          ],
          route: [
            (s.channel, s.lanDirect),
            (s.encoder, 'H.264 High · AMD (GPU)'),
            (s.capture, 'WGC'),
            (s.decoder, 'D3D11 (GPU)'),
            ('IP', '192.168.1.42'),
          ],
        );
      }
      // Live: follows the once-a-second samples while open.
      return ValueListenableBuilder(
        valueListenable: stats,
        builder: (context, st, _) {
          String or(String? v) => v ?? '—';
          final channel = sessionChannelLabel(s, st);
          return _NetworkCard(
            signal: sessionSignalColor(c, st, isLive: true),
            latency:
                '${s.latency}：${st.rtt == null ? s.measuring : '${st.rtt} ms'}',
            stats: [
              if (st.renderRates case final rate?)
                (s.decodeAndTexture, '${rate.decode.toStringAsFixed(1)} / ${rate.texture.toStringAsFixed(1)} fps'),
              (s.frameRate, st.fps == null ? '—' : '${st.fps!.round()} fps'),
              (
                s.bandwidth,
                st.kbps == null
                    ? '—'
                    : '${(st.kbps! / 1000).toStringAsFixed(1)} Mbps',
              ),
              (
                s.loss,
                st.loss == null ? '—' : '${st.loss!.toStringAsFixed(1)}%',
              ),
              (
                s.resolution,
                st.size == null
                    ? '—'
                    : '${st.size!.width.toInt()} × ${st.size!.height.toInt()}',
              ),
            ],
            route: [
              (s.channel, or(channel)),
              (s.encoder, or(st.encoder)),
              (s.capture, or(st.capture)),
              (s.decoder, or(st.decoder)),
              if (st.displayMode case final mode?)
                (s.displayMode, sessionDisplayModeLabel(s, mode)),
              if (sessionRefreshRateLabel(s, st) case final refresh?)
                (s.refreshRate, refresh),
              (s.frameLatency, sessionFrameLatencyDetail(s, st)),
              ('IP', or(st.address)),
            ],
          );
        },
      );
    },
  );
}

/// Network popover: latency headline, live numbers, then the route.
class _NetworkCard extends StatelessWidget {
  const _NetworkCard({
    required this.signal,
    required this.latency,
    required this.stats,
    required this.route,
  });
  final Color signal;
  final String latency;
  final List<(String, String)> stats, route;

  @override
  Widget build(BuildContext context) {
    final t = context.or.text;
    return ORPopoverCard(
      width: 300,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.signal, size: 18, color: signal),
              const SizedBox(width: ORSpace.sm),
              Text(latency, style: t.headline),
            ],
          ),
          const SizedBox(height: ORSpace.md),
          ORKeyValueList(dense: true, entries: stats),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.sm),
            child: ORDivider(),
          ),
          ORKeyValueList(dense: true, entries: route),
        ],
      ),
    );
  }
}
