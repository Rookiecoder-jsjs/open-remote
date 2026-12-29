// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../state.dart';

/// The broker verifies account bindings or an assistance credential. Only
/// the local bridge can attest a LAN pairing. Assistance excludes terminals.
enum HostService {
  desktop,
  files,
  terminal;

  bool canAccept(
    Map<String, Object?> event, {
    required bool local,
    bool requireApproval = false,
  }) {
    if (event['kind'] != 'request' || event['verified'] != true) return false;
    // The LAN bridge applies the switch before displacing a desktop session.
    // With auto disabled only a handoff already approved here is verified.
    if (requireApproval && (!local || this != desktop)) return false;
    final account = event['account'] == true;
    if (event['assist'] == true) {
      if (local || account || this == terminal) return false;
    } else if (local == account) {
      return false;
    }
    return switch (this) {
      desktop => event['mode'] == 'control' || event['mode'] == 'view',
      files => event['mode'] == 'files',
      terminal => event['mode'] == 'terminal',
    };
  }
}

/// The host still answers each request, including when no dialog is needed.
extension AppStateHost on AppState {
  /// Keep the old host running while the directory socket obtains consent.
  Future<String> requestAccountTakeover(String id, String mode, String name, String platform) async {
    final previous = _incoming;
    if (_disposed || _quitting || !_hostWanted || previous == null || previous.local ||
        pendingRequest != null || (mode != 'control' && mode != 'view')) {
      return 'deny';
    }
    _takeoverGrant = null;
    if (!_requireApproval) return mode;
    final request = IncomingRequest(
      name: name, platform: platform, control: mode == 'control', replacing: true, verified: true,
    );
    final decision = Completer<String>();
    _set(() => _accountTakeover = (id: id, request: request, decision: decision));
    final answer = await decision.future.timeout(const Duration(seconds: 45), onTimeout: () => 'deny');
    if (!identical(_accountTakeover?.request, request)) return 'deny';
    _set(() => _accountTakeover = null);
    if (!identical(_incoming, previous) || (answer != 'view' && answer != mode)) return 'deny';
    // The agent reports session-ended before it receives the new request.
    // Only that exact verified join can consume this one-shot approval.
    _takeoverGrant = (id: id, mode: answer, until: DateTime.now().add(const Duration(seconds: 12)));
    return answer;
  }

  void cancelAccountTakeover(String id) {
    if (_takeoverGrant?.id == id) _takeoverGrant = null;
    final pending = _accountTakeover;
    if (pending == null || pending.id != id) return;
    _set(() => _accountTakeover = null);
    if (!pending.decision.isCompleted) pending.decision.complete('deny');
  }

  bool _consumeTakeover(Map<String, Object?> event) {
    final grant = _takeoverGrant;
    _takeoverGrant = null;
    return grant != null && event['account'] == true && event['assist'] != true &&
        grant.id == event['takeoverId'] && grant.mode == event['mode'] &&
        DateTime.now().isBefore(grant.until);
  }

  Future<bool> approveDeviceTool(IncomingDeviceTool request) {
    final tool = switch (request.operation) {
      'shutdown' => HostTool.shutdown,
      'restart' => HostTool.restart,
      'map' => HostTool.map,
      _ => null,
    };
    if (tool == null || request.expires == null) return Future.value(false);
    return _confirmHostTool(
      tool,
      request.from ?? '',
      DateTime.fromMillisecondsSinceEpoch(request.expires! * 1000),
      port: request.port,
    );
  }

  Future<bool> _confirmHostTool(
    HostTool tool,
    String name,
    DateTime deadline, {
    LanPeer? peer,
    int? port,
  }) async {
    if (_disposed || _quitting || !deadline.isAfter(DateTime.now())) {
      return false;
    }
    if (!_requireApproval) return true;
    if (_toolRequest != null) return false;
    final request = IncomingRequest(
      name: name,
      platform: peer?.platform ?? '',
      local: peer != null,
      control: false,
      tool: tool,
      port: port,
    );
    final decision = Completer<bool>();
    _set(() => _toolRequest = (
      request: request,
      lanId: peer?.id,
      decision: decision,
    ));
    final timer = Timer(deadline.difference(DateTime.now()), () {
      _answerHostTool(request, false);
    });
    try {
      final allowed = await decision.future;
      return allowed && !_disposed && !_quitting && deadline.isAfter(DateTime.now());
    } finally {
      timer.cancel();
    }
  }

  void _answerHostTool(IncomingRequest? request, bool allow) {
    final pending = _toolRequest;
    if (pending == null || !identical(pending.request, request)) return;
    _toolRequest = null;
    pending.decision.complete(allow);
    _notify();
  }

  Future<void> answerFilesRequest(bool granted) async {
    if (_filesRequest == null && _lanFilesRequest != null) {
      _set(() => _lanFilesRequest = null);
      _lanWorkers['files']?.send({
        'kind': 'approval',
        'mode': granted ? 'files' : 'deny',
      });
      return;
    }
    if (_filesRequest == null) return;
    _set(() => _filesRequest = null);
    _filesHost?.send({'kind': 'approval', 'mode': granted ? 'files' : 'deny'});
  }

  Future<String> _answerHost(ORRemoteHost host, String mode) async {
    final requestId = _hostRequestId;
    final videoEncoder = mode == 'deny' ? null : await VideoChoice.encoder.load();
    return host.answer(
      mode,
      requestId: requestId,
      privacy: _hostPrivacy,
      lockOnEnd: _hostLockOnEnd,
      videoEncoder: videoEncoder == 'auto' ? null : videoEncoder,
    );
  }

  // Repeated desktop mode changes make the main engine retain Metal
  // resources across sessions. Session windows have separate engines.
  Future<void> _boundHostCache() async {
    if (_hostCacheBounded || kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return;
    _hostCacheBounded = true;
    try {
      await SystemChannels.skia.invokeMethod<bool>(
        'Skia.setResourceCacheMaxBytes',
        24 * 1024 * 1024,
      );
    } on MissingPluginException {
      // Embedders without a Skia context have no cache to bound.
    } on PlatformException {
      _hostCacheBounded = false;
    }
  }

  /// Agent lifetime is independent of individual incoming sessions.
  Future<void> _startHost() async {
    _hostRetry?.cancel();
    if (!_hostWanted || _host != null || !ORRemote.supported || !connected) {
      return;
    }
    final session = client.session;
    final device = client.device;
    final server = client.server;
    if (session == null || device == null || server == null) return;
    final ORRemoteHost host;
    try {
      final available = await ORRemote.available();
      if (!_hostWanted ||
          _host != null ||
          session.token != client.session?.token) {
        return;
      }
      if (!available.host || !available.helper) {
        if (available.host && !available.helper) {
          _hostFailures++;
          _scheduleHost();
        }
        return;
      }
      host = await ORRemoteHost.start(
        server: server.toString(),
        token: session.token,
        device: device.id,
        name: _effectiveDeviceName(device.name),
        privacy: _hostPrivacy,
        lockOnEnd: _hostLockOnEnd,
      );
    } on PlatformException {
      _hostFailures++;
      _scheduleHost();
      return;
    }
    if (!_hostWanted || _host != null || session.token != client.session?.token) {
      unawaited(host.stop());
      return;
    }
    _host = host;
    _hostOnline = false;
    host.events.listen(
      (e) => _onHostEvent(host, e),
      onDone: () => _onHostEvent(host, const {'kind': 'ended'}),
    );
  }

  Future<void> _startFilesHost(int epoch) async {
    final server = client.server;
    final device = client.device;
    final session = client.session;
    final platform = localPlatform();
    if (!_hostWanted || epoch != _filesEpoch || _filesHost != null ||
        (platform != 'macos' && platform != 'windows' && platform != 'linux') ||
        server == null || device == null || session == null) {
      return;
    }
    final FilesProcess host;
    try {
      host = await FilesProcess.start('files-host', server.toString());
    } on FileHelperUnavailable {
      return;
    } catch (_) {
      _scheduleFilesHost(epoch);
      return;
    }
    if (!_hostWanted || epoch != _filesEpoch) {
      host.stop();
      return;
    }
    _filesHost = host;
    StreamSubscription<Map<String, dynamic>>? events;
    void ended() {
      if (!identical(host, _filesHost)) return;
      events?.cancel().ignore();
      host.stop();
      _filesHost = null;
      _set(() => _filesRequest = null);
      _scheduleFilesHost(epoch);
    }

    events = host.events.listen((event) {
      if (!identical(host, _filesHost)) return;
      switch (event['kind']) {
        case 'ready':
          _filesFailures = 0;
        case 'request':
          final assist = event['assist'] == true;
          if (HostService.files.canAccept(event, local: false, requireApproval: _requireApproval)) {
            host.send({'kind': 'approval', 'mode': 'files'});
            return;
          }
          final requester = event['requester'] as Map<String, dynamic>?;
          _set(() => _filesRequest = IncomingRequest(
            name: requester?['name'] as String? ?? '',
            platform: requester?['platform'] as String? ?? '',
            control: false,
            files: true,
            assist: assist,
            verified: event['verified'] == true,
            requesterUser: event['requesterUser'] as String? ?? '',
          ));
        case 'connected':
          if (_filesRequest != null) _set(() => _filesRequest = null);
      }
    }, onError: (Object _) => ended(), onDone: ended);
    host.send({
      'token': session.token,
      'device': {
        'id': device.id,
        'name': device.name,
        'platform': platform,
        'accepts': true,
      },
    });
  }

  void _scheduleFilesHost(int epoch) {
    if (!_hostWanted || epoch != _filesEpoch) return;
    _filesRetry?.cancel();
    final delay = 1 << min(_filesFailures++, 5);
    _filesRetry = Timer(Duration(seconds: delay), () => _startFilesHost(epoch));
  }

  void _scheduleHost({bool afterSession = false}) {
    if (!_hostWanted) return;
    // Back off while it cannot even come online (server down, signed out).
    final seconds = _hostFailures == 0 ? 1 : min(30, 1 << min(_hostFailures, 5));
    _hostRetry?.cancel();
    _hostRetry = Timer(
      afterSession ? const Duration(milliseconds: 100) : Duration(seconds: seconds),
      () => unawaited(_startHost()),
    );
  }

  void _onHostEvent(ORRemoteHost host, Map<String, Object?> e) {
    final local = identical(host, _lanHost);
    if (!local && !identical(host, _host)) return;
    final kind = e['kind'];
    if (kind == 'request') {
      if (_receivingHost != null && _receivingHost != host) {
        unawaited(
          host.answer(
            'deny',
            requestId: e['requestId'] as String?,
            privacy: false,
            lockOnEnd: false,
          ),
        );
        return;
      }
      _receivingHost = host;
      if (local) _lanHostReleased ??= Completer<void>();
    }
    if (local && (kind == 'offline' || kind == 'online')) return;
    if (local && (kind == 'ended' || kind == 'session-ended')) {
      if (kind == 'ended') _lanHost = null;
      _lanHostReleased?.complete();
      _lanHostReleased = null;
    }
    if (_receivingHost != host && kind != 'online' && kind != 'offline') {
      if (!local && kind == 'ended') {
        _host = null;
        _scheduleHost();
      }
      return;
    }
    if (_incomingAWDLNotice.receive(e)) {
      _notify();
      return;
    }
    switch (e['kind']) {
      case 'offline':
        _hostOnline = false;
      case 'online':
        _hostOnline = true;
        _hostFailures = 0;
      case 'request':
        _hostRequestId = e['requestId'] as String?;
        final name = e['name'] as String?;
        final assist = e['assist'] == true;
        final requesterUser = e['requesterUser'] as String? ?? '';
        _requestFrom = IncomingRequest(
          name: name == null || name.isEmpty ? '' : name,
          platform: e['platform'] as String? ?? '',
          control: e['mode'] == 'control',
          local: local,
          assist: assist,
          verified: e['verified'] == true,
          requesterUser: requesterUser,
        );
        final approved = !local && _consumeTakeover(e);
        if (HostService.desktop.canAccept(e, local: local, requireApproval: _requireApproval && !approved)) {
          unawaited(_answerHost(host, _requestFrom!.control ? 'control' : 'view'));
          return;
        }
        _set(() => _request = _requestFrom);
      case 'recovering':
      case 'recovered':
        _set(() => _hostRecovering = e['kind'] == 'recovering');
      case 'connected':
        logSessionStart('host');
        lan.reportUsage(local ? 'lan' : 'account');
        client.setLanBusy(local);
        unawaited(_boundHostCache());
        _hostRecovering = false;
        final from = _requestFrom;
        _set(() {
          _request = null;
          _incoming = IncomingSession(
            name: from?.name ?? '',
            platform: from?.platform ?? '',
            control: e['mode'] == 'control',
            local: local,
            assist: from?.assist ?? false,
            requesterUser: from?.requesterUser ?? '',
          );
          _controlled = true;
          _controlledSince = DateTime.now();
          // The full "本机被控中" page first; it collapses to the sidebar card.
          _controlledExpanded = true;
        });
      case 'error':
        final error = e['error'] as String?;
        if (error == 'permission-screen' || error == 'permission-input') {
          denied(error == 'permission-screen' ? 'screen' : 'input', 'host');
          _set(() => _hostProblem = error);
        }
      case 'session-ended':
      case 'ended':
        _receivingHost = null;
        if (_accountTakeover case final pending?) cancelAccountTakeover(pending.id);
        _answerHandoff('deny');
        lan.reportUsage('');
        client.setLanBusy(false);
        final exited = !local && e['kind'] == 'ended';
        _hostRequestId = null;
        _incomingAWDLNotice.close();
        _incomingAWDLNotice = AWDLNotice();
        final afterSession = _hostOnline && _incoming != null;
        if (exited) {
          _host = null;
          if (!_hostOnline) _hostFailures++;
          _hostOnline = false;
        }
        _hostRecovering = false;
        _set(() {
          _request = null;
          _requestFrom = null;
          if (_incoming != null) {
            _incoming = null;
            _controlled = false;
          }
        });
        if (exited) _scheduleHost(afterSession: afterSession);
    }
  }

  /// Bind a reply to the exact request shown, including after a timeout.
  Future<void> answerRequest(String mode, {IncomingRequest? request}) async {
    final takeover = _accountTakeover;
    if (takeover != null && identical(request, takeover.request)) {
      if (!takeover.decision.isCompleted) takeover.decision.complete(mode);
      return;
    }
    if (request?.tool != null) {
      _answerHostTool(request, mode == 'allow');
      return;
    }
    if (request != null && identical(request, _handoff?.request)) {
      _answerHandoff(mode);
      return;
    }
    final terminalId = request?.terminalId;
    if (terminalId != null) {
      final pending = _terminalRequests[terminalId];
      if (pending == null || !identical(pending.request, request)) return;
      _set(() => _terminalRequests.remove(terminalId));
      pending.answer.complete(mode == 'terminal');
      return;
    }
    if (request != null && !identical(request, _request)) return;
    final host = _receivingHost;
    _set(() => _request = null);
    if (host != null) await _answerHost(host, mode);
  }

  /// Ends the incoming session (or, in the demo, the fake one).
  void endIncoming() {
    if (_incoming != null) {
      unawaited(_receivingHost?.endSession(requestId: _hostRequestId));
    } else {
      controlled = false;
    }
  }

  void _stopHost() {
    if (incomingTool?.local == false) _answerHostTool(incomingTool, false);
    final keep = _lanHost != null && _receivingHost == _lanHost;
    if (!keep) {
      lan.reportUsage('');
      _receivingHost = null;
      _incomingAWDLNotice.close();
      _incomingAWDLNotice = AWDLNotice();
      _hostRequestId = null;
    }
    secondDisplay.endSessions();
    _hostWanted = false;
    _takeoverGrant = null;
    if (_accountTakeover case final pending?) cancelAccountTakeover(pending.id);
    _stopTerminal();
    _filesEpoch++;
    _filesRetry?.cancel();
    _filesFailures = 0;
    _filesHost?.stop();
    _filesHost = null;
    _filesRequest = null;
    closeFileTransferTabs(keepLocal: !_quitting && !_disposed);
    for (final key in ProcessSessionWindows.allWindowKeys.toList()) {
      if (key.startsWith('terminal:') &&
          (_quitting || _disposed || !ProcessSessionWindows.isLocal(key))) {
        ProcessSessionWindows.invoke(key, 'close').ignore();
      }
    }
    unawaited(closeFileTransferWindows(keepLocal: !_quitting && !_disposed));
    _hostRetry?.cancel();
    final host = _host;
    _host = null;
    if (host != null) unawaited(host.stop());
    if (keep) return;
    _request = null;
    _requestFrom = null;
    if (_incoming != null) {
      _incoming = null;
      _controlled = false;
    }
  }
}
