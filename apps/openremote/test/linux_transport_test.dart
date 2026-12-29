// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_native/diagnostic_io.dart';
import 'package:openremote_native/src/linux_remote.dart';

void main() {
  test('helpers exclude proxies and server credentials across namespaces', () {
    for (final name in [
      'HTTP_PROXY',
      'https_proxy',
      'All_Proxy',
      'OPENREMOTE_HOST_KEY',
      'OPENREMOTE_TURN_SECRET',
      'example_host_key',
      'Example_Turn_Secret',
    ]) {
      expect(shouldInheritHelperVariable(name), isFalse, reason: name);
    }
    for (final name in ['PATH', 'NO_PROXY', 'OPENREMOTE_HOST_CONFIG', 'EXAMPLE_HOST_KEY_FILE']) {
      expect(shouldInheritHelperVariable(name), isTrue, reason: name);
    }
  });

  test(
    'Linux IPC handles fragmented headers, UTF-8 and consecutive packets',
    () async {
      final f = hostCommand({'mode': '控制'});
      final packets = await mediaFrames(
        Stream.fromIterable([
          f.sublist(0, 2),
          f.sublist(2, 6),
          [...f.sublist(6), ...f],
        ]),
      ).toList();
      expect(packets.length, 2);
      for (final (kind, data) in packets) {
        expect(kind, 3);
        expect(jsonDecode(utf8.decode(data)), {'mode': '控制'});
      }
    },
  );
  test('Linux IPC rejects malformed lengths and truncated packets', () async {
    for (final bytes in [
      [1, 0, 0, 0, 0],
      [1, 255, 255, 255, 255],
      [1, 0, 0, 0, 2, 1],
      [1],
    ]) {
      await expectLater(
        mediaFrames(Stream.value(bytes)).drain<void>(),
        throwsFormatException,
      );
    }
  });

  test('LinuxMicrophoneSession follows Mac/Windows control protocol and packet format', () async {
    final commands = <Map<String, dynamic>>[];
    final events = <Map<String, dynamic>>[];
    final starts = <(String, int, String?)>[];
    final stops = <String>[];

    final mic = LinuxMicrophoneSession(
      sessionId: 's1',
      sendCommand: commands.add,
      emit: events.add,
      startCapture: (sid, epoch, uid) async => starts.add((sid, epoch, uid)),
      stopCapture: (sid) async => stops.add(sid),
    );
    addTearDown(mic.close);

    // Unavailable before microphone-available.
    mic.setMicrophone(true);
    expect(commands, isEmpty);
    expect(events.removeLast(), {
      'kind': 'microphone-state',
      'error': 'microphone-link-unavailable',
    });

    // Becomes available -> start -> setup -> ready -> capture started -> packets.
    expect(mic.handleViewerEvent({'kind': 'microphone-available'}), isFalse);
    mic.setMicrophone(true, inputUid: 'alsa_input.usb', installDriver: true);
    expect(commands.removeLast(), {
      'kind': 'microphone-start',
      'epoch': 1,
      'installDriver': true,
    });

    expect(
      mic.handleViewerEvent({'kind': 'microphone-setup', 'epoch': 1}),
      isTrue,
    );
    expect(events.removeLast(), {'kind': 'microphone-setup'});

    // Preserve legacy callbacks and forward the two stages from newer hosts.
    for (final stage in ['', 'download', 'install']) {
      expect(
        mic.handleViewerEvent({
          'kind': 'microphone-setup',
          'epoch': 1,
          'stage': stage,
        }),
        isTrue,
      );
      final event = events.removeLast();
      if (stage.isEmpty) {
        expect(event, {'kind': 'microphone-setup'});
      } else {
        expect(event, {'kind': 'microphone-setup', 'stage': stage});
      }
    }

    // Stale epoch is ignored.
    expect(
      mic.handleViewerEvent({'kind': 'microphone-ready', 'epoch': 99}),
      isTrue,
    );
    expect(starts, isEmpty);

    expect(
      mic.handleViewerEvent({'kind': 'microphone-ready', 'epoch': 1}),
      isTrue,
    );
    expect(starts.single, ('s1', 1, 'alsa_input.usb'));

    mic.onCaptureStarted(1);
    expect(events.removeLast(), {'kind': 'microphone-state', 'enabled': true});

    final opus = Uint8List.fromList([0xf8, 0xff, 0xfe]);
    mic.onCapturePacket(1, opus);
    expect(commands.removeLast(), {
      'kind': 'microphone-packet',
      'epoch': 1,
      'packet': base64Encode(opus),
    });

    // Oversize packets (> 1275 bytes) and wrong-epoch packets are dropped.
    mic.onCapturePacket(1, Uint8List(1276));
    mic.onCapturePacket(2, opus);
    expect(commands, isEmpty);

    // Switching input stops old epoch silently and starts a new epoch.
    mic.setMicrophone(true, inputUid: null);
    expect(stops, ['s1']);
    expect(commands, [
      {'kind': 'microphone-stop', 'epoch': 1},
      {'kind': 'microphone-start', 'epoch': 2, 'installDriver': false},
    ]);
    expect(events, isEmpty);
    commands.clear();

    // Capture permission error stops epoch 2 and reports error.
    expect(
      mic.handleViewerEvent({'kind': 'microphone-ready', 'epoch': 2}),
      isTrue,
    );
    expect(starts.last, ('s1', 2, null));
    mic.onCaptureError(2, 'microphone-permission-denied');
    expect(commands.removeLast(), {'kind': 'microphone-stop', 'epoch': 2});
    expect(events.removeLast(), {
      'kind': 'microphone-state',
      'enabled': false,
      'error': 'microphone-permission-denied',
    });

    // Recovering stops active capture.
    mic.setMicrophone(true);
    expect(commands.removeLast()['epoch'], 3);
    expect(
      mic.handleViewerEvent({'kind': 'microphone-ready', 'epoch': 3}),
      isTrue,
    );
    mic.onCaptureStarted(3);
    events.clear();
    expect(
      mic.handleViewerEvent({'kind': 'state', 'state': 'recovering'}),
      isFalse,
    );
    expect(commands.removeLast(), {'kind': 'microphone-stop', 'epoch': 3});
    expect(events.removeLast(), {'kind': 'microphone-state', 'enabled': false});
  });
}
