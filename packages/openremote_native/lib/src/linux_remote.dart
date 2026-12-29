// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:openremote_native/diagnostic_io.dart';

// Only Linux desktop sessions use the process-backed transport. A mobile
// widget test running on Linux must still go through its mock platform channel.
MethodChannel remoteChannel() =>
    Platform.isLinux && defaultTargetPlatform == TargetPlatform.linux
        ? _LinuxChannel()
        : const MethodChannel('openremote_native/remote');

typedef _Map = Map<String, dynamic>;
const _windows = MethodChannel('openremote_native/detached');
const _native = MethodChannel('openremote_native');
const _mic = MethodChannel('openremote_native/linux_microphone');
final _bin = File(Platform.resolvedExecutable).parent.path;
final _helper = '$_bin/open-remote';
final _worker = '$_bin/open-remote-linux-worker';

// hostio/protocol.go. Header and payload may each span several pipe reads.
Uint8List hostCommand(Map<String, Object?> value) {
  final data = utf8.encode(jsonEncode(value));
  final frame = Uint8List(data.length + 5)..[0] = 3;
  ByteData.sublistView(frame).setUint32(1, data.length);
  frame.setRange(5, frame.length, data);
  return frame;
}

Stream<(int, Uint8List)> mediaFrames(Stream<List<int>> stream) async* {
  final header = Uint8List(5);
  Uint8List? body;
  var pos = 0;
  await for (final chunk in stream) {
    var start = 0;
    while (start < chunk.length) {
      final out = body ?? header;
      final count = (out.length - pos).clamp(0, chunk.length - start);
      out.setRange(pos, pos + count, chunk, start);
      pos += count;
      start += count;
      if (pos != out.length) continue;
      pos = 0;
      if (body == null) {
        final size = ByteData.sublistView(header).getUint32(1);
        if (size == 0 || size > (header[0] == 6 ? 32 : 4) * 1024 * 1024) {
          throw const FormatException('invalid media frame');
        }
        body = Uint8List(size);
      } else {
        yield (header[0], body);
        body = null;
      }
    }
  }
  if (pos != 0 || body != null) {
    throw const FormatException('truncated media frame');
  }
}

Future<Process> _start(String exe, List<String> args) async {
  final p = await Process.start(
    exe,
    args,
    includeParentEnvironment: false,
    environment: {
      for (final e in Platform.environment.entries)
        if (shouldInheritHelperVariable(e.key)) e.key: e.value,
      ...helperEnvironment,
    },
  );
  captureHelper(p, exe==_worker ? 'worker' : args.first == 'viewer' ? 'viewer' : 'host');
  p.stdin.done.ignore();
  return p;
}

class LinuxMicrophoneSession {
  LinuxMicrophoneSession({
    required this.sessionId,
    required this.sendCommand,
    required this.emit,
    required this.startCapture,
    required this.stopCapture,
  });

  final String sessionId;
  final void Function(Map<String, dynamic>) sendCommand;
  final void Function(Map<String, dynamic>) emit;
  final Future<void> Function(String sessionId, int epoch, String? inputUid)
  startCapture;
  final Future<void> Function(String sessionId) stopCapture;

  bool available = false;
  int _sequence = 0;
  int? _epoch;
  String? _inputUid;
  Timer? _timeout;
  bool _closed = false;

  void setMicrophone(
    bool enabled, {
    String? inputUid,
    bool installDriver = false,
  }) {
    if (_closed) return;
    if (!enabled) {
      stop();
      return;
    }
    final uid = (inputUid != null && inputUid.isNotEmpty) ? inputUid : null;
    if (_epoch != null) {
      if (_inputUid == uid) return;
      stop(notify: false);
    }
    if (!available) {
      emit({
        'kind': 'microphone-state',
        'error': 'microphone-link-unavailable',
      });
      return;
    }
    final epoch = ++_sequence;
    _epoch = epoch;
    _inputUid = uid;
    _waitFor(
      epoch,
      const Duration(seconds: 5),
      'microphone-link-unavailable',
    );
    sendCommand({
      'kind': 'microphone-start',
      'epoch': epoch,
      'installDriver': installDriver,
    });
  }

  void _waitFor(int epoch, Duration duration, String error) {
    _timeout?.cancel();
    _timeout = Timer(duration, () {
      if (!_closed && _epoch == epoch) {
        _timeout = null;
        stop(error: error);
      }
    });
  }

  /// Handles viewer control events for microphone signaling. Returns true when
  /// [event] is consumed internally and should not be forwarded raw to Flutter.
  bool handleViewerEvent(Map<String, dynamic> event) {
    if (_closed) return false;
    switch (event['kind']) {
      case 'microphone-available':
        available = true;
        return false;
      case 'microphone-unavailable':
        available = false;
        stop();
        return false;
      case 'state' when event['state'] == 'recovering':
        stop();
        return false;
      case 'microphone-setup' || 'microphone-ready' || 'microphone-error':
        final epoch = (event['epoch'] as num?)?.toInt();
        if (epoch == null || epoch != _epoch) return true;
        if (event['kind'] == 'microphone-setup') {
          if (_timeout != null) {
            final stage = event['stage'];
            final (seconds, reason) = switch (stage) {
              'download' => (215, 'mic-download-timeout'),
              'install' => (180, 'mic-setup-timeout'),
              _ => (125, 'virtual-device-install-cancelled'),
            };
            _waitFor(epoch, Duration(seconds: seconds), reason);
            emit({
              'kind': 'microphone-setup',
              if (stage == 'download' || stage == 'install') 'stage': stage,
            });
          }
        } else if (event['kind'] == 'microphone-ready') {
          if (_timeout != null) {
            _timeout?.cancel();
            _timeout = null;
            unawaited(
              startCapture(sessionId, epoch, _inputUid).catchError((Object _) {
                onCaptureError(epoch, 'microphone-capture-failed');
              }),
            );
          }
        } else {
          final raw = event['error'] as String?;
          stop(
            error: (raw != null && raw.isNotEmpty)
                ? raw
                : 'microphone-link-unavailable',
          );
        }
        return true;
      default:
        return false;
    }
  }

  void onCaptureStarted(int epoch) {
    if (_closed || _epoch != epoch) return;
    emit({'kind': 'microphone-state', 'enabled': true});
  }

  void onCapturePacket(int epoch, Uint8List bytes) {
    if (_closed || _epoch != epoch || bytes.isEmpty || bytes.length > 1275) {
      return;
    }
    sendCommand({
      'kind': 'microphone-packet',
      'epoch': epoch,
      'packet': base64Encode(bytes),
    });
  }

  void onCaptureError(int epoch, String error) {
    if (_closed || _epoch != epoch) return;
    stop(error: error.isNotEmpty ? error : 'microphone-capture-failed');
  }

  void stop({String? error, bool notify = true}) {
    final epoch = _epoch;
    _epoch = null;
    _timeout?.cancel();
    _timeout = null;
    if (epoch != null) {
      unawaited(stopCapture(sessionId).catchError((Object _) {}));
      sendCommand({'kind': 'microphone-stop', 'epoch': epoch});
    }
    if (notify && (epoch != null || error != null)) {
      emit({
        'kind': 'microphone-state',
        'enabled': false,
        'error': ?error,
      });
    }
  }

  void close() {
    stop();
    _closed = true;
  }
}

class _Session {
  _Session(this.id, this.host, this.process, this.emit) {
    if (!host) {
      microphone = LinuxMicrophoneSession(
        sessionId: id,
        sendCommand: command,
        emit: emit,
        startCapture: (sid, epoch, uid) => _mic.invokeMethod<void>('start', {
          'session': sid,
          'epoch': epoch,
          'inputUid': ?uid,
        }),
        stopCapture: (sid) => _mic.invokeMethod<void>('stop', {'session': sid}),
      );
    }
  }
  final String id;
  final bool host;
  final Process process;
  final void Function(_Map) emit;
  LinuxMicrophoneSession? microphone;
  Process? worker;
  bool muted = false, stopped = false, audio = false;
  String? pending, active;
  int sequence = 0;
  String mode = 'deny';
  int? texture;
  String? decoder;
  (int, int)? size;
  void command(_Map m) {
    if (stopped) return;
    if (host) {
      process.stdin.add(hostCommand(m));
    } else {
      process.stdin.writeln(jsonEncode(m));
    }
  }

  final screens = <int, _Map>{};
  final apps = <int, _Map>{};
  final auxiliary = <(int, int), int>{};
  final opened = <int, _Map>{};
  String device = '远程设备', deviceKey = '';
  int screenEpoch = 0;
  bool control = false;

  Future<void> reconcile(_Map e, bool app) async {
    final rows = app ? apps : screens;
    final raw = app ? e['streams'] : e['multiscreen']?['tiles'];
    final next = {
      for (final r in (raw as List? ?? const []).whereType<_Map>())
        r['slot'] as int: r,
    };
    final kind = app ? 11 : 10;
    final epoch = app ? 0 : (e['multiscreen']?['epoch'] as int? ?? 0);
    for (final slot in rows.keys.toList()) {
      if (next[slot] != null &&
          (app
              ? rows[slot]!['epoch'] == next[slot]!['epoch']
              : screenEpoch == epoch)) {
        continue;
      }
      final key = (kind, slot);
      final t = slot == 0 ? texture : auxiliary.remove(key);
      if (t != null) {
        hide(t);
        if (slot != 0) await _native.invokeMethod<void>('disposeTexture', t);
      }
    }
    rows
      ..clear()
      ..addAll(next);
    if (!app) screenEpoch = epoch;
    for (final slot in next.keys) {
      final key = (kind, slot);
      if (slot == 0 || auxiliary.containsKey(key)) continue;
      final t = (await _native.invokeMethod<int>('createTexture'))!;
      if (stopped) {
        await _native.invokeMethod<void>('disposeTexture', t);
        return;
      }
      auxiliary[key] = t;
      if (app) {
        command({
          'kind': 'window-keyframe',
          'slot': slot,
          'epoch': next[slot]!['epoch'],
        });
      }
    }
    if (!app) {
      e['textures'] = {
        for (final i in rows.keys)
          if (i > 0) '$i': auxiliary[(10, i)],
      };
    } else {
      for (final entry in rows.entries) {
        final row = entry.value;
        final title = (row['title'] as String? ?? '').trim();
        show(
          auxiliary[(11, entry.key)]!,
          row,
          title.isEmpty ? row['appName'] as String? ?? '窗口' : title,
          'app-${row["appName"]}-${entry.key}',
          -1,
        );
      }
    }
  }

  void hide(int t) {
    if (opened.remove(t) != null) {
      _windows.invokeMethod<void>('hide', {'texture': t}).ignore();
    }
  }

  void show(int t, _Map row, String title, String key, int monitor) {
    opened[t] = row;
    _windows.invokeMethod<void>('show', {
      'texture': t,
      'title': '$device · ${title.isEmpty ? "窗口" : title}',
      'key': '$deviceKey/$key',
      'monitor': monitor,
      'slot': row['slot'],
      'app': key.startsWith('app-'),
    }).ignore();
  }

  void windowEvent(int t, _Map event) {
    final row = opened[t];
    if (row == null) return;
    final app = row['windowId'] != null;
    if (event['kind'] == 'close') {
      hide(t);
      if (app) {
        command({
          'kind': 'window-close',
          'slot': row['slot'],
          'epoch': row['epoch'],
        });
      } else {
        emit({
          'kind': 'multiscreen-window-closed',
          'slot': row['slot'],
          'epoch': screenEpoch,
        });
      }
      return;
    }
    if (!control) return;
    if (app) {
      event.addAll({
        'targetWindow': row['windowId'],
        'windowEpoch': row['epoch'],
      });
    } else if (event['x'] != null) {
      event.addAll({
        'targetDisplay': row['id'],
        'multiScreenEpoch': screenEpoch,
      });
    }
    command({'kind': 'input', 'input': event});
  }

  void quality(_Map c) {
    if (c['kind'] == 'desktop-window-info') {
      if (c['device'] case final String d) device = d;
      if (c['deviceKey'] case final String k) deviceKey = k;
      return;
    }
    if (c['kind'] == 'desktop-window-stats') {
      return;
    }
    if (c['kind'] == 'multiscreen-presentation') {
      final slots = c['slots'] as List? ?? const [];
      for (final entry in screens.entries) {
        final slot = entry.key, t = slot == 0 ? texture : auxiliary[(10, slot)];
        if (t == null) continue;
        if (!slots.contains(slot)) {
          hide(t);
          continue;
        }
        show(
          t,
          entry.value,
          c['titles']['$slot'],
          'screen-${c["numbers"]["$slot"]}',
          c['tile'] == true ? slots.indexOf(slot) : -1,
        );
      }
    }
    if (c['kind'] == 'window-focus-main') {
      _windows.invokeMethod<void>('focus').ignore();
      return;
    }
    command(c);
  }

  void detach() {
    final old = worker;
    worker = null;
    old?.stdin.close().ignore();
    old?.kill();
  }

  void stop() {
    if (stopped) return;
    microphone?.close();
    stopped = true;
    detach();
    process.stdin.close().ignore();
    process.kill();
    for (final t in opened.keys.toList()) {
      hide(t);
    }
    for (final t in auxiliary.values) {
      _native.invokeMethod<void>('disposeTexture', t).ignore();
    }
    auxiliary.clear();
    if (texture != null) {
      _native.invokeMethod<void>('disposeTexture', texture).ignore();
    }
    if (host) _native.invokeMethod<void>('controlled', false).ignore();
  }

  Future<String> answer(_Map a) async {
    final key = pending;
    if (key == null || key != a['requestId']) return 'deny';
    pending = null;
    var grant = a['mode'];
    if (grant == 'control' && mode != 'control') grant = 'view';
    if (grant != 'control' && grant != 'view') grant = 'deny';
    if (grant != 'deny') {
      try {
        final child = await _start(_worker, []);
        if (stopped || active != key) {
          child.kill();
          return 'deny';
        }
        worker = child;
        unawaited(_relay(child));
      } on ProcessException {
        grant = 'deny';
      }
    }
    mode = grant;
    command({
      'mode': grant,
      'audio': audio,
      'clipboard': true,
      'clipboardV2': true,
    });
    return mode;
  }

  Future<void> _relay(Process child) async {
    try {
      await for (final (kind, chunk) in mediaFrames(child.stdout)) {
        if (worker != child) return;
        // Never splice an end-session command into a partial worker frame.
        final header = Uint8List(5)..[0] = kind;
        ByteData.sublistView(header).setUint32(1, chunk.length);
        process.stdin.add(header);
        process.stdin.add(chunk);
        await process.stdin.flush();
      }
    } catch (_) {
      /* Close the session if the worker or agent disappears. */
    }
    if (worker == child) stop();
  }

  Future<void> serve() async {
    await for (final line
        in process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final e = jsonDecode(line) as _Map;
      switch (e['kind']) {
        case 'ready':
          emit({'kind': 'online'});
        case 'request':
          pending = active = '$id-${++sequence}';
          mode = e['mode'] as String;
          emit({...e, ...?e['requester'] as _Map?, 'requestId': pending});
        case 'session-ended':
          active = pending = null;
          detach();
          command({'kind': 'host-clean'});
          _native.invokeMethod<void>('controlled', false).ignore();
          emit(e);
        case 'offline':
        case 'error':
          emit(e);
        case 'heartbeat':
          break;
        default:
          worker?.stdin.writeln(line);
          if (e['kind'] == 'connected') {
            _native.invokeMethod<void>('controlled', true).ignore();
            emit({...e, 'mode': mode});
          } else if ({'recovering', 'recovered'}.contains(e['kind'])) {
            emit(e);
          }
      }
    }
  }

  Future<void> view() async {
    await for (final (kind, data) in mediaFrames(process.stdout)) {
      if (stopped) return;
      if (kind == 3 || kind == 6 || kind == 12) {
        final e = jsonDecode(utf8.decode(data)) as _Map;
        if (e['kind'] == 'ended') return;
        if (e['kind'] == 'accepted') control = e['mode'] == 'control';
        if (e['kind'] == 'window-state' || e['kind'] == 'multiscreen-state') {
          await reconcile(e, e['kind'] == 'window-state');
        }
        if (microphone?.handleViewerEvent(e) == true) continue;
        emit(e);
      } else if ((kind == 10 || kind == 11) && data.length > 5) {
        final slot = data.first;
        final epoch = ByteData.sublistView(data).getUint32(1);
        final t = auxiliary[(kind, slot)];
        if (t == null ||
            epoch != (kind == 10 ? screenEpoch : apps[slot]?['epoch'])) {
          continue;
        }
        await _native.invokeMethod<Object?>('media', {
          'texture': t,
          'kind': 1,
          'bytes': Uint8List.sublistView(data, 5),
        });
      } else if (kind == 1 || kind == 2 && !muted) {
        // The native lanes preserve order independently. Never block the
        // viewer pipe on a slow audio sink, nor queue a full second of video.
        final lane = kind == 1 ? _video : _audio;
        while (lane.isNotEmpty && lane.first.isCompleted) {
          lane.removeFirst();
        }
        if (lane.length >= 6) {
          if (kind == 2) continue;
          await lane.removeFirst().future;
        }
        if (stopped) return;
        final done = Completer<void>();
        lane.add(done);
        unawaited(_submit(kind, data, done));
      }
    }
  }

  final _decodeWatch = DecodeFailureWatch();
  final _audio = Queue<Completer<void>>();
  final _video = Queue<Completer<void>>();

  Future<void> _submit(int kind, Uint8List data, Completer<void> done) async {
    try {
      final m = await _native.invokeMapMethod<String, dynamic>('media', {
        'texture': texture,
        'kind': kind,
        'bytes': data,
      });
      if (stopped) return;
      if (kind == 1 && _decodeWatch.observe(decoded: m != null)) {
        emit({'kind': 'decode-failed'});
      }
      if (m == null) return;
      if (m['textureFps'] is num) {
        emit({'kind': 'linux-render-rate', ...m});
      }
      if (m['decoder'] != decoder) {
        decoder = m['decoder'];
        emit({'kind': 'decoder', 'decoder': decoder});
      }
      final dimensions = (m['width'] as int, m['height'] as int);
      if (size != dimensions) {
        size = dimensions;
        emit({'kind': 'video-size', 'width': size!.$1, 'height': size!.$2});
      }
    } catch (_) {
      if (!stopped) {
        emit({'kind': 'error', 'error': 'Linux media service failed'});
        stop();
      }
    } finally {
      done.complete();
    }
  }
}

/// Finds a decoder that gives no picture while video keeps arriving. Reports
/// once until a picture decodes again. Short losses recover on a keyframe.
class DecodeFailureWatch {
  final _clock = Stopwatch()..start();
  Duration? _since;
  Duration _last = Duration.zero;
  int _frames = 0;
  bool _reported = false;

  bool observe({required bool decoded, Duration? at}) {
    final now = at ?? _clock.elapsed;
    final pause = now - _last;
    _last = now;
    if (decoded) {
      _since = null;
      _reported = false;
      return false;
    }
    if (_since == null || pause > const Duration(seconds: 1)) {
      _since = now;
      _frames = 0;
    }
    _frames++;
    if (_reported || _frames < 10 || now - _since! < const Duration(seconds: 3)) return false;
    return _reported = true;
  }
}

class _LinuxChannel extends MethodChannel {
  _LinuxChannel() : super('openremote_native/remote') {
    _windows.setMethodCallHandler((call) async {
      final event = Map<String, dynamic>.from(call.arguments as Map);
      final t = event.remove('texture') as int;
      for (final session in sessions.values) {
        session.windowEvent(t, event);
      }
    });
    _mic.setMethodCallHandler((call) async {
      final args = call.arguments;
      if (args is! Map) return;
      final sid = args['session'] as String?;
      final epoch = (args['epoch'] as num?)?.toInt();
      final session = sid == null ? null : sessions[sid];
      final mic = session?.microphone;
      if (mic == null || epoch == null) return;
      switch (call.method) {
        case 'started':
          mic.onCaptureStarted(epoch);
        case 'packet':
          final bytes = args['bytes'];
          if (bytes is Uint8List) mic.onCapturePacket(epoch, bytes);
        case 'error':
          mic.onCaptureError(epoch, (args['error'] as String?) ?? '');
      }
    });
  }
  Future<dynamic> Function(MethodCall)? handler;
  final sessions = <String, _Session>{};
  int next = 0;
  @override
  void setMethodCallHandler(Future<dynamic> Function(MethodCall)? h) {
    handler = h;
  }

  Future<void> run(_Session s) async {
    try {
      await (s.host ? s.serve() : s.view());
    } catch (_) {
      if (!s.stopped) {
        s.emit({'kind': 'error', 'error': 'Linux media service failed'});
      }
    } finally {
      sessions.remove(s.id);
      s.stop();
      s.emit({'kind': 'ended'});
    }
  }

  Future<Object?> start(bool host, _Map a) async {
    final id = '${++next}';
    final p = await _start(_helper, [
      host ? 'agent' : 'viewer',
      '-server',
      a['server'],
      if (host) ...['-resident', '-account', '-prepare-video'],
      '-codecs',
      'h264',
    ]);
    final s = _Session(id, host, p, (event) {
      handler?.call(
        MethodCall(host ? 'hostEvent' : 'viewerEvent', {
          'id': id,
          'event': event,
        }),
      );
    });
    try {
      if (host) {
        final probe = await Process.run(_worker, [
          '--probe',
        ]).timeout(const Duration(seconds: 10));
        final info = jsonDecode(probe.stdout) as _Map;
        if (info['x11'] != true || (info['codecs'] as List).isEmpty) {
          throw PlatformException(code: 'permission-screen');
        }
        s.audio = info['audio'] == true;
        s.command({
          'token': a['token'],
          'takeoverApproval': true,
          'device': {
            'id': a['device'],
            'name': a['name'],
            'platform': 'linux',
            'accepts': true,
          },
        });
      } else {
        s.texture = await _native.invokeMethod<int>('createTexture');
        s.command({
          ...a,
          'kind': 'connect',
          'multiscreen': true,
          'windowRemote': true,
        });
      }
      sessions[id] = s;
      Timer.run(() => run(s));
      return host ? id : {'id': id, 'textureId': s.texture};
    } on PlatformException {
      s.stop();
      rethrow;
    } catch (_) {
      s.stop();
      throw PlatformException(code: 'start_failed');
    }
  }

  Future<Object?> dispatch(String method, _Map a) async {
    final s = sessions[a['id']];
    final x11 =
        Platform.environment['DISPLAY'] != null &&
        Platform.environment['XDG_SESSION_TYPE'] != 'wayland';
    switch (method) {
      case 'available':
        return {
          'helper': File(_helper).existsSync(),
          'host': x11 && File(_worker).existsSync(),
        };
      case 'hostPermissions':
        return {'screen': x11, 'input': x11, 'fullDisk': true};
      case 'hostStart':
      case 'viewerStart':
        return start(method == 'hostStart', a);
      case 'hostAnswer':
        return s?.answer(a);
      case 'hostEndSession':
        if (s != null && s.active != null && s.active == a['requestId']) {
          s.command({'kind': 'end-session'});
        }
      case 'hostStop':
      case 'viewerStop':
        s?.stop();
      case 'viewerMute':
        s?.muted = a['muted'] == true;
      case 'viewerMicrophone':
        if (s == null || s.microphone == null) {
          throw PlatformException(code: 'invalid_request');
        }
        s.microphone!.setMicrophone(
          a['enabled'] == true,
          inputUid: a['inputUid'] as String?,
          installDriver: a['installDriver'] == true,
        );
      case 'microphoneInputs':
        try {
          return await _mic.invokeListMethod<Object?>('inputs') ?? const [];
        } on MissingPluginException {
          return const <Object?>[];
        } on PlatformException {
          return const <Object?>[];
        }
      case 'viewerQuality':
        s?.quality(Map<String, dynamic>.from(a['command']));
      case 'viewerInput':
        s?.command({'kind': 'input', 'input': a['input']});
      case 'viewerClipboard':
        s?.command({
          'kind': a['clip']['id'] == null ? 'clipboard' : 'clipboard-v2',
          'clip': a['clip'],
        });
      case 'viewerLaunch':
        s?.command({
          'kind': 'launch-app',
          'id': a['requestId'],
          'appId': a['appId'],
        });
      case 'localClipboardWrite':
      case 'localClipboardRead':
      case 'localClipboardRevision':
        if (method == 'localClipboardWrite') {
          if (a['format'] != 'text/plain') return null;
          if (a['expectedRevision'] case final String revision) {
            if (await dispatch('localClipboardRevision', {}) != revision) {
              return null;
            }
          }
          await Clipboard.setData(
            ClipboardData(text: utf8.decode(base64Decode(a['data']))),
          );
        }
        final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (text == null) return null;
        if (method == 'localClipboardRead') {
          return {
            'format': 'text/plain',
            'data': base64Encode(utf8.encode(text)),
          };
        }
        return '${text.length}-${text.hashCode}';
      default:
        throw MissingPluginException(method);
    }
    return null;
  }

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    try {
      return await dispatch(method, Map<String, dynamic>.from(arguments ?? {}))
          as T?;
    } on ProcessException {
      throw PlatformException(code: 'start_failed');
    }
  }
}
