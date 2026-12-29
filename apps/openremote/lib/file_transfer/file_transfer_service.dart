// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../pages/session/remote_models.dart';
import 'files_process.dart';

const computerPath = '__computer__';

List<Map<String, dynamic>> _objects(Object? value) =>
    (value as List?)?.cast<Map<String, dynamic>>() ?? const [];

class FileEntry {
  FileEntry(this.data);

  final Map<String, dynamic> data;
  String get path => data['path'] as String;
  String get name => data['name'] as String;
  String get kind => data['kind'] as String;
  String? get special => data['specialType'] as String?;
  String get extension => data['ext'] as String? ?? '';
  int get size => data['size'] as int? ?? -1;
  int get modified => data['modTime'] as int? ?? 0;
  bool get directory => kind != 'file';
  bool get mutable => data['mutable'] == true;
  bool get writable => kind == 'dir' && data['writable'] == true;
  bool get transferable =>
      (kind == 'dir' || kind == 'file') && data['symlink'] != true;

  Map<String, Object?> toItem() => {
    'path': path,
    'name': name,
    'isDir': directory,
    'size': size,
    'modTime': modified,
  };
}

class FilePaneState {
  FilePaneState({required this.remote});

  final bool remote;
  String get side => remote ? 'remote' : 'local';
  String path = '';
  String parent = '';
  bool writable = false;
  String hostname = '';
  List<FileEntry> shortcuts = const [];
  List<FileEntry> entries = const [];
  final selected = <String>{};
  final history = <String>[];
  final _folderSelections = <String, Set<String>>{};

  /// Where a Shift-click range starts.
  String? anchor;
  bool busy = false;
  Object? error;
  int _generation = 0;

  List<FileEntry> get selection => [
    for (final entry in entries)
      if (selected.contains(entry.path)) entry,
  ];
}

class FileTransferService extends ChangeNotifier {
  FileTransferService(this.target, {this.localStart, this.relayOnly = false});

  final RemoteTarget target;
  final bool relayOnly;

  /// Resolves the folder the local pane opens in (the receive folder on
  /// desktop); null falls back to the helper's default.
  final Future<String?> Function()? localStart;
  final local = FilePaneState(remote: false);
  final remote = FilePaneState(remote: true);
  List<Map<String, dynamic>> tasks = const [];
  String state = 'connecting';
  String route = '';
  int? rtt;
  Object? error;
  bool get connected => state == 'connected';

  FilesProcess? _process;
  StreamSubscription<Map<String, dynamic>>? _events;
  bool _starting = false;
  bool _disposed = false;
  int _nextId = 0;
  final _replies = <String, Completer<Map<String, dynamic>>>{};

  Future<void> connect() async {
    if (_disposed || _starting) return;
    state = 'connecting';
    route = '';
    rtt = null;
    error = null;
    tasks = const [];
    remote
      ..selected.clear()
      ..history.clear()
      .._folderSelections.clear()
      ..path = ''
      ..parent = ''
      ..entries = const []
      ..shortcuts = const []
      ..busy = false
      ..writable = false
      ..error = null;
    remote._generation++;
    notifyListeners();
    if (_process == null) {
      _starting = true;
      try {
        final process = await FilesProcess.start('files-client', target.server);
        if (_disposed) {
          process.stop();
          return;
        }
        _process = process;
        _events = process.events.listen(
          _onEvent,
          onError: _processEnded,
          onDone: () => _processEnded(),
        );
      } catch (e) {
        if (!_disposed) {
          local.error = e;
          _processEnded(e);
        }
        return;
      } finally {
        _starting = false;
      }
    }
    _process?.send({
      'kind': 'connect',
      ...target.toArguments(),
      if (relayOnly && !target.isLan) 'relayOnly': true,
    });
  }

  void _processEnded([Object? reason]) {
    _process?.stop();
    _process = null;
    _events?.cancel().ignore();
    _events = null;
    for (final reply in _replies.values) {
      reply.completeError(const FileSessionUnavailable());
    }
    _replies.clear();
    if (_disposed) return;
    state = 'failed';
    error = reason ?? const FileSessionUnavailable();
    notifyListeners();
  }

  void _onEvent(Map<String, dynamic> e) {
    if (_disposed) return;
    final reply = _replies.remove(e['reqId']);
    if (reply != null) {
      final failure = e['error'] as String?;
      if (failure == null) {
        reply.complete(e);
      } else {
        reply.completeError(FileOperationFailure(failure));
      }
      return;
    }
    switch (e['kind']) {
      case 'local_sys_info':
      case 'remote_sys_info':
        final pane = e['kind'] == 'local_sys_info' ? local : remote;
        final info = e['info'] as Map<String, dynamic>;
        pane.hostname = info['hostname'] as String? ?? '';
        pane.shortcuts = _objects(info['shortcuts'])
            .map(FileEntry.new)
            .toList();
        final fallback = pane.remote
            ? info['defaultRemote'] as String? ?? computerPath
            : info['defaultLocal'] as String? ?? computerPath;
        final start = pane.remote ? null : localStart;
        unawaited(
          start == null
              ? browse(pane, fallback)
              : start().then(
                  (folder) => browse(pane, folder ?? fallback),
                  onError: (Object _) => browse(pane, fallback),
                ),
        );
      case 'state':
        final next = e['state'] as String;
        state = next == 'waiting' && !target.expectsAssistPrompt ? 'connecting' : next;
        final failure = e['error'] as String?;
        error = failure == null ? null : FileOperationFailure(failure);
        if (state == 'failed' || state == 'ended') {
          tasks = [
            for (final task in tasks)
              if (const {'queued', 'running', 'paused'}.contains(task['state']))
                {...task, 'state': 'interrupted', 'speedBps': 0}
              else
                task,
          ];
        }
      case 'route':
        route = e['route'] as String? ?? '';
        rtt = e['rtt'] as int?;
      case 'tasks':
        if (state == 'ended' || state == 'failed') return;
        tasks = _objects(e['tasks']);
      case 'refresh':
        final pane = e['side'] == 'local' ? local : remote;
        if (e['dir'] == pane.path && !pane.busy) {
          unawaited(browse(pane, pane.path));
        }
    }
    notifyListeners();
  }

  Future<Map<String, dynamic>> request(
    String kind, [
    Map<String, Object?> params = const {},
  ]) async {
    final process = _process;
    if (process == null) throw const FileSessionUnavailable();
    final id = '${++_nextId}';
    final reply = Completer<Map<String, dynamic>>();
    _replies[id] = reply;
    try {
      process.send({'kind': kind, 'reqId': id, ...params});
      return await reply.future.timeout(const Duration(seconds: 25));
    } finally {
      _replies.remove(id);
    }
  }

  Future<void> browse(
    FilePaneState pane,
    String path, {
    bool back = false,
    bool mobile = false,
  }) async {
    if (_disposed) return;
    final generation = ++pane._generation;
    pane
      ..busy = true
      ..error = null;
    notifyListeners();
    try {
      final response = await request('${pane.side}_list', {'path': path});
      if (_disposed || generation != pane._generation) return;
      final list = response['list'] as Map<String, dynamic>;
      final newPath = list['path'] as String;
      final changed = pane.path != newPath;
      // Commit navigation only once the latest listing succeeds. A breadcrumb
      // may skip several visits, while desktop Back uses a single history step.
      if (mobile && changed && pane.path.isNotEmpty) {
        final index = pane.history.lastIndexOf(newPath);
        if (index < 0) {
          pane.history.add(pane.path);
          pane._folderSelections[pane.path] = {...pane.selected};
        } else {
          for (final skipped in pane.history.skip(index + 1)) {
            pane._folderSelections.remove(skipped);
          }
          pane.history.removeRange(index, pane.history.length);
        }
      } else if (back && pane.history.isNotEmpty) {
        pane.history.removeLast();
      } else if (pane.path.isNotEmpty && changed) {
        pane.history.add(pane.path);
      }
      pane
        ..path = newPath
        ..parent = list['parentPath'] as String
        ..writable = list['writable'] == true
        ..entries = _objects(list['entries']).map(FileEntry.new).toList();
      if (changed) {
        pane.selected.clear();
        if (mobile) {
          pane.selected.addAll(pane._folderSelections.remove(newPath) ?? const <String>[]);
        }
      }
      pane.selected.retainAll(pane.entries.map((entry) => entry.path));
    } catch (e) {
      if (!_disposed && generation == pane._generation) pane.error = e;
    } finally {
      if (!_disposed && generation == pane._generation) {
        pane.busy = false;
        notifyListeners();
      }
    }
  }

  void select(FilePaneState pane, Iterable<String> paths, {String? anchor}) {
    pane.selected
      ..clear()
      ..addAll(paths);
    if (anchor != null) pane.anchor = anchor;
    notifyListeners();
  }

  /// The entries of [path] on [pane]'s side, from the open listing when it
  /// is the current folder.
  Future<List<FileEntry>> entriesOf(FilePaneState pane, String path) async {
    if (path == pane.path && !pane.busy) return pane.entries;
    final response = await request('${pane.side}_list', {'path': path});
    final list = response['list'] as Map<String, dynamic>;
    return _objects(list['entries']).map(FileEntry.new).toList();
  }

  /// [conflict] is "rename", "overwrite" or "skip" for names that already
  /// exist in [destination].
  Future<void> enqueue({
    required bool fromRemote,
    required List<Map<String, Object?>> items,
    required String destination,
    String conflict = 'rename',
  }) async {
    await request('enqueue', {
      'direction': fromRemote ? 'download' : 'upload',
      'items': items,
      'destDir': destination,
      'conflict': conflict,
    });
  }

  void taskCommand(String kind, [String? id]) {
    _process?.send({'kind': kind, 'taskId': ?id});
  }

  @override
  void dispose() {
    _disposed = true;
    _processEnded();
    super.dispose();
  }
}

class FileOperationFailure implements Exception {
  const FileOperationFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class FileSessionUnavailable implements Exception {
  const FileSessionUnavailable();
}
