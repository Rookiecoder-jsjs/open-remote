// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/session/session_coordinator.dart';
import 'package:openremote_app/pages/session/session_ipc_protocol.dart';
import 'package:openremote_app/pages/session/session_ipc_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('transport ready keeps the cover up until the first picture', () {
    final coord = SessionCoordinator(deviceName: 'Windows', connecting: true);
    addTearDown(coord.dispose);
    coord.onPhase(RemotePhase.preparingVideo, null);
    expect(coord.phase, RemotePhase.preparingVideo);
    expect(coord.connecting, isTrue);
    coord.onPhase(RemotePhase.streaming, null);
    expect(coord.connecting, isFalse);
  });

  test('SessionCoordinator shares showNetworkOverlay across main and IPC child while keeping per-window stats independent', () async {
    final coord = SessionCoordinator(
      deviceName: 'WIN-TEST',
      connecting: false,
      sessionId: 'sess-coord-1',
    );
    await coord.restorePreferences();
    final local = coord.createLocalClient();

    // Seed shared link stats on main stream.
    coord.stats.value = const RemoteStats(
      route: 'direct',
      protocol: 'udp',
      remoteType: 'host',
      address: '192.0.2.42',
      rtt: 7,
      loss: 0.0,
      fps: 60,
      kbps: 14000,
      size: Size(2560, 1440),
      codec: 'h265',
      encoder: 'H.265 · AMF',
      decoder: 'H.265 · VT',
    );

    // Seed an independent display:1 stream stat.
    coord.updateViewportStreamStats(
      'display:1',
      const WindowStreamStats(
        fps: 90,
        kbps: 19500,
        size: Size(1920, 1080),
        codec: 'h265',
        decoder: 'H.265 · VT (display 2)',
      ),
    );
    coord.setStreamToken('display:1', 'tok-d1');

    // Attach a child viewport over in-memory IPC.
    final (hubSide, childSide) = InMemoryIpcTransport.pair();
    coord.ipcHub.registerViewport('display:1', hubSide);
    final child = IpcSessionClient(
      sessionId: coord.sessionId,
      viewportId: 'display:1',
      kind: ViewportKind.display,
      slot: 1,
      epoch: 1,
      transport: childSide,
    );
    await child.connect();

    // Initially network overlay is off on both main and child.
    expect(local.shared.value.showNetworkOverlay, isFalse);
    expect(child.shared.value.showNetworkOverlay, isFalse);

    // Child toggles showNetworkOverlay -> main AND child flip to true!
    await child.dispatch(SessionCommand.toggleNetworkOverlay(true));
    await Future<void>.delayed(Duration.zero);
    expect(coord.showNetworkOverlay, isTrue);
    expect(local.shared.value.showNetworkOverlay, isTrue);
    expect(child.shared.value.showNetworkOverlay, isTrue);

    // Main toggles it back off -> child flips back to false!
    await local.dispatch(SessionCommand.toggleNetworkOverlay(false));
    await Future<void>.delayed(Duration.zero);
    expect(coord.showNetworkOverlay, isFalse);
    expect(child.shared.value.showNetworkOverlay, isFalse);

    // Main and child report independent video stats while sharing link stats.
    expect(local.viewport.value.stats.fps, 60);
    expect(local.viewport.value.stats.size, const Size(2560, 1440));
    expect(local.viewport.value.stats.rtt, 7);

    expect(child.viewport.value.streamToken, 'tok-d1');
    expect(child.viewport.value.stats.fps, 90);
    expect(child.viewport.value.stats.kbps, 19500);
    expect(child.viewport.value.stats.size, const Size(1920, 1080));
    expect(child.viewport.value.stats.rtt, 7);
    expect(child.viewport.value.stats.route, 'direct');

    child.dispose();
    local.dispose();
    coord.dispose();
  });

  test('SessionCoordinator routes security, cursor, quality, and disconnect commands', () async {
    final coord = SessionCoordinator(
      deviceName: 'WIN-CMD',
      connecting: false,
      sessionId: 'sess-coord-2',
    );
    await coord.restorePreferences();
    int? bitrateSent;
    String? codecSent;
    var disconnected = false;
    coord.onSetBitrate = (bps) => bitrateSent = bps;
    coord.onSetVideoCodec = (codec) => codecSent = codec;
    coord.onDisconnect = () => disconnected = true;

    await coord.dispatch(SessionCommand.setLocalCursor(false));
    expect(coord.localCursor, isFalse);
    expect(coord.sharedState.value.localCursor, isFalse);

    await coord.dispatch(SessionCommand.setBitrate(8000000));
    expect(bitrateSent, 8000000);
    expect(coord.preferredBitrate, 8000000);

    await coord.dispatch(SessionCommand.setVideoCodec('av1'));
    expect(codecSent, 'av1');

    await coord.dispatch(SessionCommand.setStreamLimit(const Size(1920, 1080)));
    expect(coord.preferredStreamLimit, const Size(1920, 1080));
    await coord.dispatch(SessionCommand.setStreamLimit(null));
    expect(coord.preferredStreamLimit, isNull);

    await coord.dispatch(SessionCommand.updateSecurity(privacy: 'black', muted: false));
    expect(coord.security.privacy, 'black');
    expect(coord.security.muted, isFalse);
    expect(coord.sharedState.value.security.privacy, 'black');
    expect(coord.sharedState.value.security.needsAttention, isFalse);

    await coord.dispatch(SessionCommand.disconnect());
    expect(disconnected, isTrue);

    coord.dispose();
  });

  test('SessionCoordinator computes per-window stats from SessionWindows streams', () async {
    final coord = SessionCoordinator(
      deviceName: 'WIN-APPS',
      connecting: false,
      sessionId: 'sess-coord-3',
    );
    coord.stats.value = const RemoteStats(route: 'relay', protocol: 'udp', rtt: 32, loss: 0.5);
    coord.remoteWindows.receive({
      'kind': 'window-state',
      'available': true,
      'streams': [
        {
          'slot': 1,
          'epoch': 4,
          'windowId': 1234,
          'pid': 88,
          'appName': 'Notepad',
          'title': 'notes.txt',
          'width': 800,
          'height': 600,
          'scale': 1.0,
          'minimized': false,
          'state': 'streaming',
          'codec': 'h264',
          'encoder': 'H.264 · AMF',
          'capture': 'WGC',
        },
      ],
    });
    coord.remoteWindows.receive({
      'kind': 'window-local-stats',
      'slot': 1,
      'epoch': 4,
      'windowId': 1234,
      'outputFps': 58.5,
      'decodeMs': 2.1,
      'frameLatencyMs': 16.0,
      'decoder': 'H.264 · VideoToolbox (GPU)',
      'videoWidth': 800,
      'videoHeight': 600,
    });

    final vp = coord.viewportStateFor('window:1');
    expect(vp, isNotNull);
    expect(vp!.kind, ViewportKind.appWindow);
    expect(vp.title, 'notes.txt');
    expect(vp.appName, 'Notepad');
    expect(vp.stats.fps, closeTo(58.5, 0.01));
    expect(vp.stats.frameLatencyMs, closeTo(16.0, 0.01));
    expect(vp.stats.decoder, 'H.264 · VideoToolbox (GPU)');
    expect(vp.stats.rtt, 32);
    expect(vp.stats.route, 'relay');

    coord.dispose();
  });
}
