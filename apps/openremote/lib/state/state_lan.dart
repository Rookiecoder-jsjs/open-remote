// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../state.dart';

/// Local helpers are demand-started after device authentication. They never
/// receive the account token. Desktop capture is shared by both trust domains.
extension LanState on AppState {
  bool get supportsLan =>
      !kIsWeb && !AppState.demoMode && ORRemote.viewerSupported;
  bool get showDevices => loggedIn || supportsLan;
  bool hasAccountDevice(String id) =>
      loggedIn && _remoteDevices.any((d) => d.id == id);
  bool lanOnly(String id) =>
      lan.paired.containsKey(id) && !hasAccountDevice(id);

  /// Marks a device next to its name. Signed out, every device is on the LAN.
  String? lanMark(S s, String id) => !loggedIn
      ? null
      : lanOnly(id)
      ? s.lanOnly
      : useLan(id)
      ? s.lanUsable
      : null;
  List<LanPeer> get nearby => [
    for (final p in lan.seen.values)
      if (p.desktop && !lan.paired.containsKey(p.id) && !hasAccountDevice(p.id))
        p,
  ];

  /// A computer appears once: paired, nearby or here.
  List<LanPeer> get recentLan => [
    for (final p in lan.recent)
      if (!lan.paired.containsKey(p.id) && !lan.seen.containsKey(p.id)) p,
  ];

  /// Account metadata stays authoritative while its directory is reachable.
  /// An expired snapshot must not prevent a trusted local connection.
  bool localServices(String id) =>
      lanOnly(id) || (deviceSyncFailure != null && lan.paired.containsKey(id));

  bool accountSession(String id) =>
      loggedIn &&
      _remoteDevices.any(
        (d) => d.id == id && d.inSession && d.remote?.lanBusy != true,
      );

  // Only an account's own session can use the server's takeover API.
  bool localSession(MockDevice device) =>
      !accountSession(device.id) && device.remote?.lanBusy == true;

  bool sessionUnavailable(MockDevice device) {
    if (controlling(device)) return false;
    if (localSession(device)) return !useLan(device.id);
    return !accountSession(device.id) &&
        lan.paired[device.id]?.accountSession == true;
  }

  bool useLan(String id) =>
      lan.access(id) != null &&
      !_remoteDevices.any(
        (d) =>
            d.id == id &&
            (d.isThis || d.platform.name != lan.paired[id]?.platform),
      ) &&
      (!hasAccountDevice(id) ||
          !_remoteDevices.any(
            (d) =>
                d.id == id &&
                d.remote?.accepts == true &&
                d.remote?.online == true &&
                (_preferRelay ||
                    (d.beingControlled && d.remote?.lanBusy != true)),
          ));

  void _startLan(SharedPreferences prefs) {
    if (!supportsLan || _disposed || _quitting) return;
    lan.prepare = (role, id) => unawaited(_prepareLan(role, id));
    lan.serve = _serveLan;
    lan.disconnected = _stopLanWorkers;
    lan.handoffEnded = (ref) {
      if (_handoff?.ref == ref) _answerHandoff('deny');
    };
    unawaited(lan.start(prefs, client.device!));
  }

  Future<LanJson?> _serveLan(LanPeer peer, String op, String ref) async {
    bool current() => !_quitting && !_disposed && lan.paired[peer.id] == peer;
    if (!current()) return null;
    if (op == 'handoff-control' || op == 'handoff-view') {
      final active = _incoming;
      if (active == null ||
          !active.local ||
          _request != null ||
          _handoff != null ||
          _lanHost == null ||
          _receivingHost != _lanHost) {
        return null;
      }
      final request = IncomingRequest(
        name: peer.alias ?? peer.name,
        platform: peer.platform,
        control: op == 'handoff-control',
        local: true,
        replacing: true,
      );
      final answer = Completer<String>();
      _set(
        () => _handoff = (
          ref: ref,
          id: peer.id,
          request: request,
          decision: answer,
        ),
      );
      final mode = await answer.future;
      if (!current() ||
          active != _incoming ||
          (mode != 'view' && !(request.control && mode == 'control'))) {
        return null;
      }
      return {'mode': mode};
    }
    if (op == 'profile') {
      final details = DeviceDetails.fromJson(
        await OpenRemoteNative.deviceDetails(),
      );
      final build = await _softwareReport();
      final image = await OpenRemoteNative.wallpaper();
      return {
        'details': details?.toJson(),
        'appVersion': build?.version,
        'appBuild': build?.build,
        'tools': true,
        if (image != null && image.length <= 300000)
          'wallpaper': base64Encode(image),
      };
    }
    // The LAN bridge authenticated this peer. Its binding can still be
    // revoked while the platform is scanning apps or locating the helper.
    final binding = peer.token;
    bool stillPaired() => current() && binding != null && peer.token == binding;
    if (_servingLanTool || !stillPaired()) return null;
    final tool = switch (op) {
      'catalog' => HostTool.catalog,
      'shutdown' => HostTool.shutdown,
      'restart' => HostTool.restart,
      _ => null,
    };
    if (tool == null) return null;
    final deadline = DateTime.now().add(const Duration(seconds: 32));
    _servingLanTool = true;
    try {
      if (!await _confirmHostTool(tool, peer.alias ?? peer.name, deadline, peer: peer) ||
          !stillPaired()) {
        return null;
      }
      if (tool == HostTool.catalog) {
        final apps = await (_appScan ??= _scanInstalledApps());
        if (!stillPaired() || !deadline.isAfter(DateTime.now())) return null;
        return {
          'apps': [
            for (final app in apps.take(1024))
              {'name': app.name, 'appId': app.appId},
          ],
        };
      }
      await deviceTools.localPower(
        op,
        () => stillPaired() && DateTime.now().isBefore(deadline),
      );
      return {};
    } finally {
      _servingLanTool = false;
    }
  }

  void _answerHandoff(String mode) {
    final pending = _handoff;
    if (pending == null) return;
    _handoff = null;
    pending.decision.complete(mode);
    if (!_disposed && !_quitting) _notify();
  }

  Future<void> _prepareLan(String role, String id) async {
    final device = client.device;
    final token = lan.hostToken;
    final pairing = lan.paired[id];
    final key = role == 'terminal' ? 'terminal:$id' : role;
    if (_disposed ||
        _quitting ||
        device == null ||
        !lan.ready ||
        !ORRemote.supported ||
        pairing == null ||
        _lanWorkers.containsKey(key) ||
        !_startingLan.add(key)) {
      return;
    }
    bool valid() =>
        !_disposed &&
        !_quitting &&
        lan.hostToken == token &&
        identical(lan.paired[id], pairing);
    try {
      if (role == 'host') {
        // A resident agent registers again only after the native host-clean
        // barrier. Only a single-use host needs a new process after release.
        final released = _lanHostReleased;
        if (released != null) {
          await released.future.timeout(const Duration(seconds: 5));
        }
        if (!valid() || _lanHost != null || _receivingHost != null) return;
        final h = await ORRemoteHost.start(
          server: lan.origin,
          token: token,
          device: device.id,
          name: device.name,
          privacy: _hostPrivacy,
          lockOnEnd: _hostLockOnEnd,
        );
        if (!valid()) {
          await h.stop();
          return;
        }
        _lanHost = h;
        void ended() => _onHostEvent(h, const {'kind': 'ended'});
        h.events.listen(
          (event) => _onHostEvent(h, event),
          onError: (Object _) => ended(),
          onDone: ended,
          cancelOnError: true,
        );
        return;
      }
      if (role != 'terminal' && role != 'files') return;
      final process = await FilesProcess.start('$role-host', lan.origin);
      if (!valid()) {
        process.stop();
        return;
      }
      _lanWorkers[key] = process;
      final pending = <String>{};
      void end() {
        if (_lanWorkers[key] != process) return;
        _lanWorkers.remove(key);
        process.stop();
        if (role == 'files') {
          _lanFilesRequest = null;
        }
        for (final request in pending) {
          _cancelTerminalRequests(request);
          _terminalPeers.remove(request);
        }
        if (role == 'terminal') _showTerminals();
        _notify();
      }

      process.events.listen(
        (e) {
          if (_lanWorkers[key] != process) return;
          final rid = 'lan:${e['id']}';
          if (e['kind'] == 'request') {
            if (!valid() || e['source'] != id || e['assist'] == true || e['account'] == true) {
              process.stop();
              return;
            }
            if (role == 'files' &&
                HostService.files.canAccept(e, local: true, requireApproval: _requireApproval)) {
              process.send({'kind': 'approval', 'mode': 'files'});
              return;
            }
            final peer = e['requester'] as Map?;
            final name = peer?['name'] as String? ?? '';
            final platform = peer?['platform'] as String? ?? '';
            if (role == 'files') {
              _set(
                () => _lanFilesRequest = IncomingRequest(
                  name: name,
                  platform: platform,
                  control: false,
                  files: true,
                  local: true,
                ),
              );
            } else {
              pending.add(rid);
              unawaited(
                requestTerminalAccess(rid, e, local: true).then((
                  answer,
                ) {
                  if (valid() && _lanWorkers[key] == process && pending.contains(rid)) {
                    process.send({
                      'kind': 'decision',
                      'id': e['id'],
                      'allow': answer,
                    });
                  }
                }),
              );
            }
          } else if (role == 'terminal' && e['kind'] == 'connected') {
            _terminalPeers[rid] = lan.paired[id]?.name ?? id;
            _showTerminals();
          } else if (role == 'terminal' && e['kind'] == 'left') {
            pending.remove(rid);
            _cancelTerminalRequests(rid);
            _terminalPeers.remove(rid);
            _showTerminals();
          } else if (e['kind'] == 'ended') {
            end();
          }
        },
        onDone: end,
        onError: (Object _) => end(),
        cancelOnError: true,
      );
      process.send({
        'token': token,
        'device': {...device.toJson(), 'accepts': true},
        if (role == 'terminal') ...{'user': pairing.pin, 'source': id},
      });
    } on TimeoutException {
      // The controller will receive a busy response if cleanup takes too long.
      return;
    } catch (_) {
      if (valid()) lan.pairingFailed?.call();
    } finally {
      _startingLan.remove(key);
    }
  }

  void forgetLan(String id) {
    if (_toolRequest?.lanId == id) _answerHostTool(incomingTool, false);
    if (_handoff?.id == id) _answerHandoff('deny');
    lan.forget(id);
    _lanWorkers['terminal:$id']?.stop();
  }

  void _stopLanWorkers() {
    if (_toolRequest?.lanId != null) _answerHostTool(incomingTool, false);
    _answerHandoff('deny');
    final h = _lanHost;
    if (h != null) {
      _onHostEvent(h, const {'kind': 'ended'});
      unawaited(h.stop());
    }
    for (final p in _lanWorkers.values) {
      p.stop();
    }
    _lanWorkers.clear();
    _lanFilesRequest = null;
    for (final id
        in _terminalRequests.keys.where((k) => k.startsWith('lan:')).toList()) {
      _cancelTerminalRequests(id);
    }
    _terminalPeers.removeWhere((id, _) => id.startsWith('lan:'));
  }
}
