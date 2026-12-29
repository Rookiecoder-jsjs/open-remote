// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

String get desktopLogs {
  final env = Platform.environment;
  if (Platform.isWindows) return '${env['LOCALAPPDATA']}/OpenRemote/logs';
  if (Platform.isMacOS) return '${env['HOME']}/Library/Logs/OpenRemote';
  final state = env['XDG_STATE_HOME'];
  return '${state == null || state.isEmpty ? "${env['HOME']}/.local/state" : state}/openremote/logs';
}

// Child processes receive their connection settings over IPC. Exclude
// proxy overrides and server credentials from every deployment namespace.
bool shouldInheritHelperVariable(String name) {
  final key = name.toLowerCase();
  return key != 'http_proxy' &&
      key != 'https_proxy' &&
      key != 'all_proxy' &&
      !key.endsWith('_host_key') &&
      !key.endsWith('_turn_secret');
}

Map<String, String> get helperEnvironment => {
  'OPENREMOTE_LOG_DIR': desktopLogs,
  'GOTRACEBACK': 'all',
};

void captureHelper(Process child, String role) {
  var lines = 0;
  child.stderr.listen((chunk) {
    lines += chunk.where((b) => b == 10).length;
    DiagnosticIO.instance.enqueue(['stderr', role, child.pid, chunk]);
  }, onError: (Object _) {});
  child.exitCode.then((code) {
    // The app stops helpers with SIGTERM/SIGKILL when a window closes; that
    // is a normal stop, not a crash.
    final stopped = code == -9 || code == -15;
    final event = code == 0
        ? 'helper_exit'
        : stopped
        ? 'helper_stopped'
        : 'helper_crashed';
    DiagnosticIO.instance.event(event, {
      'role': role,
      'exitCode': code,
      'stderrTailLines': lines,
    }, error: code != 0 && !stopped);
  }).ignore();
}

const mib = 1024 * 1024;
final logName = RegExp(
  r'^(app|helper|native|crash-go|hang|session-proc)(-(main|win|viewer|agent|worker|host|files-client|files-host|terminal-client|terminal-host|service|mobile|[0-9]{1,16}))+([.]stderr)?([.]1)?[.](jsonl|log)$',
);

List<File> logFiles(Directory dir) => dir
    .listSync(followLinks: false)
    .whereType<File>()
    .where((f) => logName.hasMatch(f.uri.pathSegments.last))
    .toList();

void pruneLogs(Directory dir, int limit) {
  final cutoff = DateTime.now().subtract(const Duration(days: 7));
  final files = <(File, FileStat)>[];
  var bytes = 0;
  for (final file in logFiles(dir)) {
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file) continue;
    files.add((file, stat));
    bytes += stat.size;
  }
  files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
  final target = bytes > limit ? limit * 4 ~/ 5 : limit;
  for (final (file, stat) in files) {
    if (!stat.modified.isBefore(cutoff) && bytes <= target) break;
    try {
      if (file.lastModifiedSync() != stat.modified) continue;
      // Direct stderr/crash descriptors can outlive their parent window.
      // Truncate in place rather than unlink the descriptor's backing inode.
      final name = file.uri.pathSegments.last;
      if ((name.startsWith('crash-go-') || name.endsWith('.stderr.log')) &&
          !name.endsWith('.1.log') &&
          stat.size > 0) {
        file.openSync(mode: FileMode.writeOnly).closeSync();
      } else {
        file.deleteSync();
      }
      bytes -= stat.size;
    } on FileSystemException {
      continue;
    }
  }
}

void appendRotating(File file, List<int> data, int limit) {
  if (file.existsSync() && file.lengthSync() + data.length > limit) {
    file.renameSync(
      file.path.replaceFirst(
        RegExp(r'\.(jsonl|log)$'),
        file.path.endsWith('.log') ? '.1.log' : '.1.jsonl',
      ),
    );
  }
  file.writeAsBytesSync(
    data.length > limit ? data.sublist(data.length - limit) : data,
    mode: FileMode.append,
  );
}

class DiagnosticIO {
  DiagnosticIO._();
  static final instance = DiagnosticIO._();
  final _clock = Stopwatch()..start();
  final _queue = ListQueue<List<Object>>(512);
  int dropped = 0;
  SendPort? _port;
  bool _busy = false;
  Completer<void>? _drained;

  // Only at engine teardown. Keep the isolate alive until the writer acknowledges
  // all queued batches, but never block window closure on an unavailable disk.
  Future<void> drain() async {
    if (!_busy && _queue.isEmpty) return;
    final done = _drained ??= Completer<void>();
    flush();
    await done.future.timeout(const Duration(milliseconds: 350), onTimeout: () {});
  }
  String? directory;
  String _sid = "-";

  Future<void> start(
    String? path, {
    required bool mobile,
    bool secondaryWindow = false,
  }) async {
    if (path == null || path.isEmpty) return;
    directory = path;
    final replies = ReceivePort();
    await Isolate.spawn(
      _writer,
      (path, mobile, secondaryWindow, replies.sendPort),
    );
    replies.listen((reply) {
      if (reply is SendPort) _port = reply;
      _busy = false;
      flush();
      if (!_busy && _queue.isEmpty) {
        _drained?.complete();
        _drained = null;
      }
    });
    Timer.periodic(const Duration(seconds: 1), (_) => flush());
  }

  void event(String name, Map<String, Object> fields, {bool error = false}) {
    if (name == "viewer_start") {
      _sid =
          's_${(_clock.elapsedMicroseconds ^ pid).toRadixString(16).padLeft(8, "0")}';
    }
    enqueue([
      'event',
      DateTime.now().toUtc(),
      _clock.elapsedMilliseconds,
      name,
      fields,
      error,
      _sid,
    ]);
    if (name == "session_ended") _sid = "-";
    if (error || name == 'session_summary') flush();
  }

  void enqueue(List<Object> item) {
    if (_queue.length == 512) {
      _queue.removeFirst();
      dropped++;
    }
    _queue.add(item);
    if (_queue.length >= 32) flush();
  }

  void flush() {
    if (_busy || _port == null || _queue.isEmpty) return;
    _busy = true;
    final batch = <List<Object>>[];
    while (_queue.isNotEmpty && batch.length < 32) {
      batch.add(_queue.removeFirst());
    }
    _port!.send((batch, dropped));
    dropped = 0;
  }
}

// Every Windows engine writes and rotates its own logs. Only the main
// engine scans their shared directory for retention and quota enforcement.
void scheduleLogMaintenance(
  void Function() clean, {
  required bool windows,
  required bool secondaryWindow,
}) {
  if (windows && secondaryWindow) return;
  Timer(const Duration(seconds: 3), clean);
  Timer.periodic(const Duration(minutes: 1), (_) => clean());
}

void _writer((String, bool, bool, SendPort) init) {
  final (path, mobile, secondaryWindow, replies) = init;
  final dir = Directory(path)..createSync(recursive: true);
  final limit = (mobile ? 2 : 4) * mib;
  final quota = (mobile ? 12 : 32) * mib;
  void clean() {
    try {
      pruneLogs(dir, quota);
    } on FileSystemException {
      return;
    }
  }

  scheduleLogMaintenance(
    clean,
    windows: Platform.isWindows,
    secondaryWindow: secondaryWindow,
  );
  final inbox = ReceivePort();
  replies.send(inbox.sendPort);
  var lost = 0;
  inbox.listen((message) {
    final (batch, dropped) = message as (List<List<Object>>, int);
    lost += dropped;
    try {
      final day = DateTime.now()
          .toUtc()
          .toIso8601String()
          .substring(0, 10)
          .replaceAll('-', '');
      final bytes = BytesBuilder(copy: false);
      for (final item in batch) {
        if (item.first == 'stderr') {
          final session = item[1] == 'session';
          final prefix = session ? 'session-proc' : 'helper-${item[1]}';
          appendRotating(
            File('$path/$prefix-${item[2]}-$day.stderr.log'),
            item[3] as List<int>,
            session ? mib ~/ 2 : 2 * mib,
          );
          continue;
        }
        final line = utf8.encode(
          '${jsonEncode({
            "ts": (item[1] as DateTime).toIso8601String(),
            "monoMs": item[2],
            "pid": pid,
            "sid": item[6],
            "proc": "flutter",
            "mod": item[3] == "jank_burst" ? "ui" : "app",
            "lvl": item[5] == true ? "ERROR" : "INFO",
            "ev": item[3],
            "kv": {...item[4] as Map, if (lost > 0) "dropped": lost},
          })}\n',
        );
        if (line.length <= 512) {
          bytes.add(line);
          lost = 0;
        } else {
          lost++;
        }
      }
      if (bytes.isNotEmpty) {
        appendRotating(
          File('$path/app-$pid-$day.jsonl'),
          bytes.takeBytes(),
          limit,
        );
      }
      clean();
      replies.send(true);
    } on FileSystemException {
      lost += batch.length;
      Timer(const Duration(seconds: 5), () => replies.send(false));
    }
  });
}
