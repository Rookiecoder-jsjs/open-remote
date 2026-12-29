// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/session/session_ipc_protocol.dart';
import 'package:openremote_app/pages/session/session_ipc_transport.dart';
import 'package:openremote_app/pages/session/session_multiscreen.dart';

void main() {
  test('host encoder restrictions propagate and clear on a fresh answer', () {
    const size = Size(7680, 4320);
    for (final reason in StreamBlockReason.values) {
      final blocked = const RemoteStats().applyStreamOptions({
        'streamBlocks': [
          {'width': 7680, 'height': 4320, 'reason': reason.name},
        ],
      });
      final received = remoteStatsFromJson(remoteStatsToJson(blocked));
      expect(received.streamBlocks[size], reason);
      expect(received.streamModes, isEmpty);
      expect(streamSelectable(size, received), isFalse);
      final refreshed = received.applyStreamOptions({
        'streamModes': [
          {'width': 7680, 'height': 4320, 'fps': 30},
        ],
      });
      expect(refreshed.streamBlocks, isEmpty);
      expect(streamSelectable(size, refreshed), isTrue);
    }
  });

  group('SessionIpcEnvelope', () {
    test('serializes and rejects wrong version or missing fields', () {
      const env = SessionIpcEnvelope(
        sessionId: 'sess-1',
        seq: 42,
        type: 'state.shared',
        requestId: 'req-7',
        payload: {'showNetworkOverlay': true},
      );
      final parsed = SessionIpcEnvelope.fromJson(env.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.version, sessionIpcProtocolVersion);
      expect(parsed.sessionId, 'sess-1');
      expect(parsed.seq, 42);
      expect(parsed.type, 'state.shared');
      expect(parsed.requestId, 'req-7');
      expect(parsed.payload['showNetworkOverlay'], true);

      expect(SessionIpcEnvelope.fromJson({'v': 2, 'sessionId': 's', 'seq': 1, 'type': 'x'}), isNull);
      expect(SessionIpcEnvelope.fromJson({'v': 1, 'sessionId': '', 'seq': 1, 'type': 'x'}), isNull);
      expect(SessionIpcEnvelope.fromJson({'v': 1, 'sessionId': 's', 'seq': -1, 'type': 'x'}), isNull);
      expect(SessionIpcEnvelope.fromJson({'v': 1, 'sessionId': 's', 'seq': 1, 'type': ''}), isNull);
    });
  });

  group('WindowStreamStats', () {
    test('merges per-window stream metrics with shared link stats', () {
      final shared = RemoteStats(
        since: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        route: 'direct',
        protocol: 'udp',
        remoteType: 'host',
        address: '192.0.2.42',
        rtt: 8,
        loss: 0.2,
        fps: 60,
        kbps: 12000,
        size: const Size(2560, 1440),
        codec: 'h265',
        encoder: 'H.265 Main · AMD (GPU)',
        decoder: 'H.265 · VideoToolbox (GPU)',
        capture: 'DXGI',
        senderIntervalMs: 5,
        receiveIntervalMs: 4,
      );
      const childStream = WindowStreamStats(
        fps: 30,
        outputFps: 29.8,
        kbps: 4200,
        size: Size(1280, 720),
        codec: 'h264',
        encoder: 'H.264 · AMF',
        decoder: 'H.264 · VideoToolbox (GPU)',
        capture: 'WGC',
        frameLatencyMs: 14.5,
      );

      final merged = childStream.mergeWithShared(shared);
      // Shared link properties preserved.
      expect(merged.route, 'direct');
      expect(merged.protocol, 'udp');
      expect(merged.rtt, 8);
      expect(merged.loss, 0.2);
      expect(merged.address, '192.0.2.42');
      expect(merged.since, shared.since);
      // Child stream properties override main stream properties.
      expect(merged.fps, closeTo(29.8, 0.01));
      expect(merged.kbps, closeTo(4200, 0.01));
      expect(merged.size, const Size(1280, 720));
      expect(merged.codec, 'h264');
      expect(merged.encoder, 'H.264 · AMF');
      expect(merged.decoder, 'H.264 · VideoToolbox (GPU)');
      expect(merged.capture, 'WGC');
      expect(merged.frameLatencyMs, closeTo(14.5, 0.01));
      expect(merged.senderIntervalMs, isNull);
    });
  });

  group('SessionIpcHub <-> IpcSessionClient', () {
    test('attach snapshot, shared showNetworkOverlay sync, per-window stats, icon cache, and close', () async {
      var shared = SessionSharedState(
        sessionId: 'sess-42',
        deviceName: 'WIN-TEST',
        isLive: true,
        showNetworkOverlay: false,
        multiScreenAvailable: true,
        multiScreenMode: MultiScreenMode.split,
        multiScreenEpoch: 3,
        sharedStats: const RemoteStats(route: 'direct', protocol: 'udp', rtt: 11, loss: 0.0),
      );
      final iconBytes = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]);
      final viewports = <String, WindowViewportState>{
        'display:1': const WindowViewportState(
          viewportId: 'display:1',
          kind: ViewportKind.display,
          slot: 1,
          epoch: 3,
          displayId: 'win-2',
          title: '虚拟屏 2',
          streamToken: 'tok-disp-1',
        ),
        'window:1': WindowViewportState(
          viewportId: 'window:1',
          kind: ViewportKind.appWindow,
          slot: 1,
          epoch: 9,
          windowId: 777,
          appName: 'Code',
          title: 'Visual Studio Code',
          iconKey: 'pid_42',
          iconBytes: iconBytes,
          streamToken: 'tok-win-1',
        ),
      };

      final receivedCommands = <SessionCommand>[];
      final receivedMetrics = <String, Map<String, Object>>{};
      final detached = <(String, String)>[];

      late final SessionIpcHub hub;
      hub = SessionIpcHub(
        sessionId: 'sess-42',
        readShared: () => shared,
        readViewport: (id) => viewports[id],
        onCommand: (cmd) async {
          receivedCommands.add(cmd);
          if (cmd.name == 'cmd.toggleNetworkOverlay') {
            shared = shared.copyWith(showNetworkOverlay: cmd.args['show'] == true);
            await hub.broadcastShared(shared);
          }
        },
        onViewportMetrics: (id, {required width, required height, required scale, required fullScreen, required visible}) {
          receivedMetrics[id] = {
            'w': width,
            'h': height,
            'scale': scale,
            'fs': fullScreen,
            'vis': visible,
          };
        },
        onViewportDetached: (id, reason) => detached.add((id, reason)),
      );

      final (hubDisp, childDisp) = InMemoryIpcTransport.pair();
      final (hubWin, childWin) = InMemoryIpcTransport.pair();
      hub.registerViewport('display:1', hubDisp);
      hub.registerViewport('window:1', hubWin);

      String? closedReasonDisp;
      String? closedReasonWin;
      final clientDisp = IpcSessionClient(
        sessionId: 'sess-42',
        viewportId: 'display:1',
        kind: ViewportKind.display,
        slot: 1,
        epoch: 3,
        transport: childDisp,
        onSessionClosed: (r) => closedReasonDisp = r,
      );
      final clientWin = IpcSessionClient(
        sessionId: 'sess-42',
        viewportId: 'window:1',
        kind: ViewportKind.appWindow,
        slot: 1,
        epoch: 9,
        transport: childWin,
        onSessionClosed: (r) => closedReasonWin = r,
      );

      await clientDisp.connect();
      await clientWin.connect();

      expect(clientDisp.attached, isTrue);
      expect(clientWin.attached, isTrue);
      expect(clientDisp.shared.value.deviceName, 'WIN-TEST');
      expect(clientDisp.viewport.value.streamToken, 'tok-disp-1');
      expect(clientWin.viewport.value.iconBytes, iconBytes);
      expect(clientDisp.shared.value.showNetworkOverlay, isFalse);
      expect(clientWin.shared.value.showNetworkOverlay, isFalse);

      // Child 1 toggles showNetworkOverlay -> hub broadcasts to BOTH children.
      await clientDisp.dispatch(SessionCommand.toggleNetworkOverlay(true));
      expect(receivedCommands.last.name, 'cmd.toggleNetworkOverlay');
      expect(clientDisp.shared.value.showNetworkOverlay, isTrue);
      expect(clientWin.shared.value.showNetworkOverlay, isTrue);

      // Push independent stream stats to each window.
      await hub.pushStats(
        'display:1',
        const WindowStreamStats(fps: 90, kbps: 18500, size: Size(2560, 1440), decoder: 'H.265 · VT'),
        const RemoteStats(route: 'direct', protocol: 'udp', rtt: 9, loss: 0.0),
      );
      await hub.pushStats(
        'window:1',
        const WindowStreamStats(fps: 45, kbps: 3200, size: Size(1024, 768), frameLatencyMs: 12),
        const RemoteStats(route: 'direct', protocol: 'udp', rtt: 9, loss: 0.0),
      );
      await Future<void>.delayed(Duration.zero);

      expect(clientDisp.viewport.value.stats.fps, 90);
      expect(clientDisp.viewport.value.stats.size, const Size(2560, 1440));
      expect(clientDisp.viewport.value.stats.rtt, 9);
      expect(clientWin.viewport.value.stats.fps, 45);
      expect(clientWin.viewport.value.stats.size, const Size(1024, 768));
      expect(clientWin.viewport.value.stats.frameLatencyMs, 12);
      expect(clientWin.viewport.value.stats.rtt, 9);

      // Incremental icon cache: updating title with same iconKey omits iconB64 on wire,
      // yet client keeps cached icon bytes.
      final sentBefore = hubWin.sentLog.length;
      await hub.pushViewport(
        'window:1',
        viewports['window:1']!.copyWith(title: 'VS Code - main.dart'),
      );
      await Future<void>.delayed(Duration.zero);
      final wireVp = hubWin.sentLog[sentBefore].payload;
      expect(wireVp.containsKey('iconB64'), isFalse);
      expect(clientWin.viewport.value.title, 'VS Code - main.dart');
      expect(clientWin.viewport.value.iconBytes, iconBytes);

      // Viewport metrics report.
      clientDisp.reportViewportMetrics(
        width: 1200,
        height: 800,
        scale: 2.0,
        fullScreen: true,
        visible: true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(receivedMetrics['display:1'], {
        'w': 1200.0,
        'h': 800.0,
        'scale': 2.0,
        'fs': true,
        'vis': true,
      });

      // Detach window:1 cleanly.
      await clientWin.detach(reason: 'user_close');
      await Future<void>.delayed(Duration.zero);
      expect(detached, [('window:1', 'user_close')]);
      expect(hub.attachedCount, 1);

      // Closing session broadcasts session.closed to remaining child (display:1).
      await hub.closeSession(reason: 'main_closed');
      await Future<void>.delayed(Duration.zero);
      expect(closedReasonDisp, 'main_closed');
      expect(closedReasonWin, isNull);

      clientDisp.dispose();
      clientWin.dispose();
    });
  });
}
