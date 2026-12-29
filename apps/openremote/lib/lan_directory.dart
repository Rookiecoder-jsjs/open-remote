// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nsd/nsd.dart' as nsd;
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'file_transfer/files_process.dart';
import 'host_name.dart';
import 'lan_identity.dart';
import 'mock.dart';
import 'network_path.dart';
import 'qr_pairing_code.dart';

typedef LanJson = Map<String, dynamic>;

class LanPeer {
  LanPeer(this.id, this.name, this.platform, this.pin);
  final String id, name, platform, pin;
  String? address, alias, token;
  // Recent addresses, newest first. A paired device may be reachable on the
  // local network at home and through Tailscale or a similar network elsewhere.
  List<String> known = const [];
  void remember(String value) => known = {value, ...known}.take(4).toList();
  bool trusted = false;
  // Only authenticated probes supply occupancy. Never persist a busy flag.
  String usage = '';
  bool get localSession => online && usage == 'lan';
  bool get accountSession => online && usage == 'account';
  DateTime? lastSeen, profileTime;
  DeviceDetails? details;
  DeviceSoftware? software;
  Uint8List? wallpaper;
  LanJson? wake;
  bool tools = false, loading = false;
  List<QuickLaunchApp> apps = const [];
  bool get desktop => ORRemote.supportsHostPlatform(platform);
  bool get online =>
      desktop &&
      trusted &&
      token != null &&
      address != null &&
      lastSeen != null;
  LanJson get identity => {
    'id': id,
    'name': name,
    'platform': platform,
    'pin': pin,
  };
  LanJson get saved => {
    ...identity,
    'alias': ?alias,
    'address': ?address,
    if (known.isNotEmpty) 'addresses': known,
    'details': ?details?.toJson(),
    'wake': ?wake,
    'apps': [
      for (final app in apps) {'appId': app.appId, 'name': app.name},
    ],
  };

  /// What stays after unpairing: enough to ask again, and no access.
  LanJson get remembered => {...identity, 'alias': ?alias, 'addresses': known};

  /// Restores a peer from [saved] or [remembered].
  static LanPeer? restore(String raw) {
    final LanPeer? p;
    try {
      final data = jsonDecode(raw) as LanJson;
      p = parse(data);
      if (p == null) return null;
      p.alias = data['alias'] as String?;
      p.address = data['address'] as String?;
      p.known = (data['addresses'] as List? ?? [?p.address])
          .whereType<String>()
          .take(4)
          .toList();
      p.details = DeviceDetails.fromJson(data['details']);
      p.wake = data['wake'] as LanJson?;
      p.apps = (data['apps'] as List? ?? const [])
          .map(QuickLaunchApp.fromNative)
          .nonNulls
          .toList();
    } catch (_) {
      return null;
    }
    return p;
  }

  static LanPeer? parse(dynamic json) {
    if (json case {
      'id': final String id,
      'name': final String name,
      'platform': final String platform,
      'pin': final String pin,
    }) {
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(pin) ||
          name.trim().isEmpty ||
          name.length > 256) {
        return null;
      }
      return LanPeer(id, name, platform, pin);
    }
    return null;
  }

  RemoteDevice merge(RemoteDevice? account) {
    final a = account;
    return RemoteDevice(
      id: id,
      name: a?.name ?? alias ?? name,
      platform: platform,
      online: online || a?.online == true,
      busy: localSession || accountSession || a?.busy == true,
      lanBusy: localSession || a?.lanBusy == true,
      accepts: online || a?.accepts == true,
      filesOnline: online || a?.filesOnline == true,
      renamed: a?.renamed ?? alias != null,
      assistId: a?.assistId,
      controllerId: a?.controllerId,
      controllerName: a?.controllerName,
      controllerPlatform: a?.controllerPlatform,
      quickLaunchVersion: a?.quickLaunchVersion,
      displayReady: a?.displayReady ?? false,
      wallpaperVersion: a?.wallpaperVersion,
      lastSeen: a?.lastSeen ?? 0,
      software: a?.software ?? software,
      details: a?.details ?? details,
      tools: a?.tools ?? tools,
      canWake: a?.canWake ?? (wake != null),
    );
  }
}

/// Physical adapters first, then overlay networks, then virtual adapters. An
/// address bound to the loopback adapter never answers another device.
List<String> lanAddressOrder(List<(String, String)> adapters) {
  final physical = RegExp(
    r'^(en|eth|wl|ethernet|以太网|wi-?fi|wlan|本地连接|无线)',
    caseSensitive: false,
  );
  int rank((String, String) a) => a.$2.startsWith('100.')
      ? 1
      : physical.hasMatch(a.$1)
      ? 0
      : 2;
  final usable = [
    for (final a in adapters)
      if (isQrPairingAddress(a.$2) && !RegExp(r'^lo\d*$').hasMatch(a.$1)) a,
  ];
  return [
    for (var r = 0; r < 3; r++)
      for (final a in usable)
        if (rank(a) == r) a.$2,
  ];
}

/// Addresses this device itself holds on the internet. A proxy or VPN tunnel
/// may carry a made-up one, so its adapter does not count.
List<String> lanPublicAddresses(List<(String, String)> adapters) {
  final tunnel = RegExp(
    r'^(lo\d*$|utun|tun|tap|wintun|meta|mihomo|clash|sing)',
    caseSensitive: false,
  );
  return {
    for (final a in adapters)
      if (isPublicPairingAddress(a.$2) && !tunnel.hasMatch(a.$1)) a.$2,
  }.take(2).toList();
}

/// Pairings belong to this installation. No server URL, credential or account
/// state is written into the directory or included in discovery records.
class LanDirectory with WidgetsBindingObserver {
  LanDirectory(this.changed);
  final VoidCallback changed;
  static const _type = '_openremote._tcp';
  late final LanIdentity _identity;
  bool identityUnavailable = false;
  bool serviceSupported = false;
  bool pairingServiceEnabled = false;
  bool changingPairingService = false;
  String? _localPin, _activeServicePin;
  bool get usingPairingService => _activeServicePin != null && ready;

  Future<bool> setPairingService(bool enable, String prompt) async {
    if (changingPairingService || _closed || !Platform.isMacOS) return false;
    if (enable && (!ready || paired.isEmpty)) return false;
    final pin = enable ? _localPin : _identity.servicePin;
    if (pin == null) return false;
    changingPairingService = true;
    changed();
    try {
      if (!await _identity.setService(enable, pin, prompt)) return false;
      pairingServiceEnabled = enable;
      if (!active && !_closed) await _launch();
      return true;
    } finally {
      changingPairingService = false;
      if (!_closed) changed();
    }
  }

  static const _store = 'lan.pairs.v1', _share = 'lan.visible.v1';
  static const _recentStore = 'lan.recent.v1', _publicStore = 'lan.public.v1';
  static const maxRecent = 5;
  final paired = <String, LanPeer>{}, seen = <String, LanPeer>{};

  /// Unpaired computers, newest first. Discovery cannot find one through
  /// Tailscale or a similar network, so its addresses are kept to pair again.
  final recent = <LanPeer>[];
  // Drops a probe reply that was on its way when the user unpaired.
  final _forgotten = <String, DateTime>{};
  // The computer the entered addresses should lead to. Null accepts any.
  LanPeer? _expected;
  final _manual = <String>{};
  List<String> _requested = const [];
  Set<String> _unanswered = const {};
  String? _requestReason;

  /// The addresses the user entered or scanned, until the host answers.
  List<String> get connecting => _requested;

  /// The last address that failed stays on the page. A toast is easy to miss.
  ({List<String> addresses, String? reason})? addressFailure;
  Timer? _addressTimeout;
  final _addresses = <String>{};
  List<String> get addresses => _addresses.toList();
  final _public = <String>[];

  /// This computer's own internet addresses, whether or not they are in use.
  List<String> get publicAddresses => _public;

  /// Whether this computer answers public addresses. Off unless the user asks:
  /// anyone on the internet may then reach the pairing port.
  bool allowPublic = false;
  String? _ticket, _hostPin;
  bool _codeOpen = false;
  Timer? _ticketRenewal;
  // The code this device scanned, kept for a retry.
  LanInvite? _invite;

  /// What the pairing code of this computer carries right now.
  LanInvite get invite {
    if (!allowPublic || _public.isEmpty || _ticket == null) {
      return LanInvite(addresses);
    }
    return LanInvite(
      [
        ...addresses.take(maxQrPairingAddresses - _public.length),
        ..._public,
      ],
      ticket: _ticket,
      pin: _hostPin,
    );
  }

  String origin = '', hostToken = '';
  bool visible = false, failed = false, discoverFailed = false;
  String? pairing;
  String? question;
  Future<bool> Function(LanPeer, String, bool)? confirm;
  VoidCallback? dismiss;
  void Function([String? reason])? pairingFailed;
  void Function(String, String)? prepare;
  VoidCallback? disconnected;
  void Function(String ref)? handoffEnded;
  String _usage = '';

  void reportUsage(String usage) {
    _usage = usage;
    if (ready) _bridge?.send({'kind': 'occupancy', 'operation': usage});
  }

  bool _closed = false, _foreground = true, _starting = false;
  int _epoch = 0;
  FilesProcess? _bridge;
  int port = 0;
  nsd.Discovery? _search;
  nsd.Registration? _ad;
  Timer? _poll, _retry, _searchFeedback;
  static const _serviceRetrySeconds = [1, 2, 4, 8, 16, 30];
  int _serviceRetryIndex = 0;
  StreamSubscription<bool>? _path;
  late SharedPreferences _prefs;
  late LocalDevice _device;
  bool get ready => origin.isNotEmpty;
  bool get active => _bridge != null;
  bool get searching =>
      _searchFeedback?.isActive == true ||
      (!ready && !failed && (_starting || active));
  String? access(String id) =>
      ready && paired[id]?.online == true ? paired[id]?.token : null;

  List<MockDevice> merge(List<MockDevice> account, String? self) {
    if (paired.isEmpty) return account;
    final remaining = Map.of(paired);
    return [
      for (final d in account)
        if (remaining.remove(d.id) case final p?
            when !d.isThis &&
                (d.remote?.platform ?? d.platform.name) == p.platform)
          MockDevice.fromRemote(p.merge(d.remote), thisId: self)
        else
          d,
      for (final p in remaining.values)
        if (p.id != self) MockDevice.fromRemote(p.merge(null), thisId: self),
    ];
  }

  Future<void> start(SharedPreferences prefs, LocalDevice d) async {
    if (_closed) return;
    _prefs = prefs;
    _device = d;
    _identity = LanIdentity(prefs, d.id, macOS: Platform.isMacOS);
    pairingServiceEnabled = _identity.servicePin != null;
    if (Platform.isMacOS) {
      unawaited(_identity.serviceSupported().then((supported) {
        if (_closed) return;
        serviceSupported = supported;
        changed();
      }));
    }
    visible = ORRemote.supported && (prefs.getBool(_share) ?? true);
    allowPublic = ORRemote.supported && (prefs.getBool(_publicStore) ?? false);
    for (final raw in prefs.getStringList(_store) ?? const <String>[]) {
      final p = LanPeer.restore(raw);
      if (p != null && p.id != d.id) paired[p.id] = p;
    }
    for (final raw in prefs.getStringList(_recentStore) ?? const <String>[]) {
      final p = LanPeer.restore(raw);
      if (p != null && p.id != d.id && !paired.containsKey(p.id)) recent.add(p);
    }
    WidgetsBinding.instance.addObserver(this);
    _path = watchNetworkPath().listen((_) {
      for (final peer in paired.values) {
        peer.lastSeen = null;
      }
      seen.clear();
      changed();
      unawaited(_discover());
    });
    changed();
    await _launch();
  }

  Future<void> _launch() async {
    if (_closed || _starting || active) return;
    _starting = true;
    _retry?.cancel();
    try {
      // Keep the unavailable state stable during a retry, until we actually
      // have the certificate from the user's selected service.
      final pin = _identity.servicePin;
      final cert = pin == null ? null : await _identity.certificate(pin);
      if (_closed) return;
      _serviceRetryIndex = 0;
      identityUnavailable = false;
      if (failed) {
        failed = discoverFailed = false;
        changed();
      }
      // Linux keeps its per-installation key inside the native helper.
      final seed = Platform.isLinux || pin != null
          ? ''
          : await _identity.load(hasPairs: paired.isNotEmpty);
      final name = await resolveLocalDeviceName().timeout(
        const Duration(seconds: 2),
        onTimeout: () => _device.name,
      );
      if (_closed) return;
      final bridge = await FilesProcess.start(
        'lan',
        'openremote://local-network-v1',
      );
      if (_closed) {
        bridge.stop();
        return;
      }
      _activeServicePin = pin;
      _bridge = bridge;
      void end() {
        if (_bridge != bridge) return;
        _bridge = null;
        _activeServicePin = _localPin = null;
        bridge.stop();
        origin = '';
        hostToken = '';
        port = 0;
        _ticket = null;
        for (final p in paired.values) {
          p.token = null;
          p.lastSeen = null;
        }
        seen.clear();
        _poll?.cancel();
        unawaited(_stopDiscovery());
        _cancelPending();
        disconnected?.call();
        _failed();
      }

      bridge.events.listen(
        (e) {
          if (_bridge == bridge && !_closed) _receive(e);
        },
        onError: (Object _) => end(),
        onDone: end,
        cancelOnError: true,
      );
      bridge.send({
        'kind': 'init',
        'device': {
          ..._device.toJson(),
          'pin': ?pin,
          'name': name.isEmpty ? _device.name : name,
        },
        if (cert != null) 'certificate': cert else 'seed': seed,
        'host': ORRemote.supported,
        'visible': visible,
        'public': allowPublic,
        'peers': [for (final p in paired.values) p.identity],
      });
    } on LanIdentityUnavailable {
      // A rejected system prompt must not be reopened by the retry timer.
      // A service may still be starting at login. Only retry that silent path.
      if (!_closed) {
        identityUnavailable = failed = true;
        final pin = _identity.servicePin;
        if (pin != null) {
          final seconds = _serviceRetrySeconds[_serviceRetryIndex];
          if (_serviceRetryIndex < _serviceRetrySeconds.length - 1) {
            _serviceRetryIndex++;
          }
          _retry = Timer(Duration(seconds: seconds), () {
            if (!_closed && pin == _identity.servicePin) unawaited(_launch());
          });
        }
        changed();
      }
    } on MissingPluginException {
      if (!_closed) {
        failed = true;
        changed();
      }
    } on FileHelperUnavailable {
      if (!_closed) {
        failed = true;
        changed();
      }
    } catch (_) {
      _failed();
    } finally {
      _starting = false;
    }
  }

  void _failed() {
    if (_closed) return;
    failed = true;
    pairing = null;
    _endRequest();
    changed();
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 30), _launch);
  }

  int _serial = 0;
  final _pending = <String, Completer<LanJson?>>{};
  Future<LanJson?> Function(LanPeer peer, String op, String ref)? serve;

  void _cancelPending() {
    for (final call in _pending.values) {
      if (!call.isCompleted) call.complete(null);
    }
    _pending.clear();
  }

  Future<LanJson> call(String id, String operation) async {
    final peer = paired[id];
    const denied = ORClientFailure('lan_unavailable');
    if (peer == null || !ready || (!peer.online && operation != 'wake')) {
      throw denied;
    }
    final ref = (++_serial).toString();
    final result = Completer<LanJson?>();
    _pending[ref] = result;
    try {
      _bridge!.send({
        'kind': 'call',
        'operation': operation,
        'id': id,
        'ref': ref,
        if (operation == 'wake') 'wake': peer.wake,
      });
      final answer = await result.future.timeout(
        const Duration(seconds: 50),
        onTimeout: () => null,
      );
      if (_closed || peer != paired[id] || answer == null) throw denied;
      return answer;
    } finally {
      _pending.remove(ref);
    }
  }

  Future<void> _respond(String id, String op, String ref) async {
    final peer = paired[id], bridge = _bridge;
    LanJson? data;
    try {
      if (peer != null && ORRemote.supported) {
        data = await serve?.call(peer, op, ref);
      }
    } catch (_) {
      data = null;
    }
    if (!_closed && bridge == _bridge) {
      bridge?.send({
        'kind': 'reply',
        'ref': ref,
        'data': peer == paired[id] ? data : null,
      });
    }
  }

  Future<void> _profile(LanPeer peer) async {
    if (!peer.online || peer.loading) return;
    peer.loading = true;
    try {
      final info = await call(peer.id, 'profile');
      final data = info['data'] as LanJson;
      final encoded = data['wallpaper'];
      peer.details = DeviceDetails.fromJson(data['details']);
      peer.software = DeviceSoftware.fromJson(data);
      peer.tools = data['tools'] == true;
      peer.wake = info['wake'] as LanJson?;
      peer.wallpaper = encoded is String && encoded.length <= 400000
          ? base64Decode(encoded)
          : null;
      peer.profileTime = DateTime.now();
      await _save();
      if (!_closed) changed();
    } catch (_) {
      // The host can go offline while gathering its display metadata.
    } finally {
      peer.loading = false;
    }
  }

  Future<List<QuickLaunchApp>> catalog(String id) async {
    final info = await call(id, 'catalog');
    final items = info['data']['apps'];
    if (items is! List) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return items.map(QuickLaunchApp.fromNative).nonNulls.toList();
  }

  Future<QuickLaunchList> pinApps(String id, List<QuickLaunchApp> items) async {
    final p = paired[id];
    if (p == null || items.length > maxQuickLaunchApps) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    p.apps = List.unmodifiable(items);
    await _save();
    return QuickLaunchList('', p.apps);
  }

  Future<void> _sign(String pin, String ref, String data) async {
    final bridge = _bridge;
    String? signature;
    try {
      signature = await _identity.sign(pin, data);
    } catch (_) {
      // Fail the handshake, without opening a fallback credential prompt.
    }
    if (!_closed && bridge == _bridge) {
      bridge?.send({'kind': 'reply', 'ref': ref, 'data': signature});
    }
  }

  void _receive(LanJson e) {
    final id = e['id'] as String?;
    switch (e['kind']) {
      case 'pairing-sign':
        if (_activeServicePin case final pin?) {
          unawaited(_sign(pin, e['ref'] as String, e['data'] as String));
        }
        return;
      case 'result':
        final pending = _pending.remove(e['ref']);
        pending?.complete(e['data'] is LanJson ? e : null);
        return;
      case 'handoff':
        if (id != null && (e['mode'] == 'control' || e['mode'] == 'view')) {
          unawaited(_respond(id, 'handoff-${e['mode']}', e['ref'] as String));
        }
        return;
      case 'handoff-ended':
        handoffEnded?.call(e['ref'] as String);
        return;
      case 'request':
        if (id != null) {
          unawaited(_respond(id, e['operation'] as String, e['ref'] as String));
        }
        return;
      case 'origin':
        final next = e['origin'] as String?;
        if (next != null && next.isNotEmpty) origin = next;
      case 'ready':
        _localPin = e['localPin'] as String?;
        failed = false;
        origin = e['origin'] as String;
        hostToken = e['token'] as String;
        port = e['port'] as int;
        reportUsage(_usage);
        if (_codeOpen) showCode(true);
        for (final p in paired.values) {
          p.token = (e['bindings'] as Map)[p.id] as String?;
          _authorizePair(p);
        }
        unawaited(_discover());
        _poll?.cancel();
        _poll = Timer.periodic(const Duration(seconds: 10), (_) => _probe());
      case 'seen':
        final p = LanPeer.parse(e['device']);
        if (p == null || p.id == _device.id || !p.desktop) return;
        final device = paired[p.id] ?? p;
        if (device.pin != p.pin || device.platform != p.platform) return;
        final probed = e['probed'] as String? ?? e['address'] as String;
        final requested = _requested.contains(probed);
        final forgotten = _forgotten[p.id];
        if (forgotten != null && !requested) {
          if (DateTime.now().difference(forgotten) <
              const Duration(seconds: 5)) {
            return;
          }
          _forgotten.remove(p.id);
        }
        final usage = e['trusted'] == true && e['usage'] is String
            ? e['usage'] as String
            : '';
        final updated =
            device.usage != usage ||
            device.lastSeen == null ||
            device.address != e['address'] ||
            device.trusted != (e['trusted'] == true);
        device.usage = usage;
        device.lastSeen = DateTime.now();
        final added = !device.known.contains(probed);
        if (added) device.remember(probed);
        device.address = e['address'] as String;
        device.trusted = e['trusted'] == true;
        seen[p.id] = device;
        if (device.online &&
            (updated ||
                device.profileTime == null ||
                DateTime.now().difference(device.profileTime!) >
                    const Duration(minutes: 5))) {
          unawaited(_profile(device));
        }
        if (addressFailure?.reason != 'closed' &&
            addressFailure?.addresses.contains(probed) == true) {
          addressFailure = null;
        }
        if (requested) {
          final expected = _expected;
          if (expected != null && expected.pin != device.pin) {
            // Another computer uses the remembered address now.
            _addressFailed(probed, 'changed');
          } else {
            _endRequest();
            if (!device.trusted) pair(device);
          }
        }
        if (!updated && !added) return;
        if (paired.containsKey(p.id) && device.trusted) unawaited(_save());
      case 'confirm':
        final d = LanPeer.parse(e['device']);
        if (d == null || id == null) return;
        question = id;
        unawaited(_ask(id, d, e['code'] as String, e['incoming'] == true));
      case 'dismiss':
        if (question == id) {
          question = null;
          dismiss?.call();
        }
      case 'paired':
        final d = LanPeer.parse(e['device']);
        if (d == null) return;
        final old = seen[d.id];
        d.token = e['token'] as String;
        d.trusted = true;
        if (old != null && old.pin == d.pin) {
          d.address = old.address;
          d.known = old.known;
          d.lastSeen = old.lastSeen;
          seen[d.id] = d;
        }
        paired[d.id] = d;
        _forgotten.remove(d.id);
        removeRecent(d.id);
        unawaited(_profile(d));
        pairing = null;
        addressFailure = null;
        _dropInvite();
        _authorizePair(d);
        unawaited(_save());
        _probe();
      case 'failed':
        pairing = null;
        _dropInvite();
        final reason = e['reason'] as String?;
        final address = seen[id]?.address;
        if (reason == 'closed' && address != null) {
          addressFailure = (addresses: [address], reason: reason);
        }
        pairingFailed?.call(reason);
      case 'unreachable':
        if (!_addressFailed(e['address'] as String?, e['reason'] as String?)) {
          return;
        }
      case 'ticket':
        _ticket = e['ticket'] as String?;
        _hostPin = e['pin'] as String?;
      case 'prepare':
        if (id != null && paired.containsKey(id)) {
          prepare?.call(e['role'] as String, id);
        }
      default:
        return;
    }
    changed();
  }

  Future<void> _ask(String id, LanPeer p, String code, bool incoming) async {
    var allow = false;
    try {
      if (await confirm?.call(p, code, incoming) == true &&
          !_closed &&
          question == id) {
        try {
          await _identity.confirm();
          identityUnavailable = false;
          allow = true;
        } catch (_) {
          identityUnavailable = true;
          if (incoming && !_closed) pairingFailed?.call();
        }
      }
    } finally {
      if (!_closed && question == id) {
        _bridge?.send({'kind': 'answer', 'id': id, 'allow': allow});
        question = null;
      }
    }
  }

  void pair(LanPeer p) {
    if (_closed || !ready || pairing != null || p.address == null) return;
    pairing = p.id;
    _bridge?.send({
      'kind': 'pair',
      'address': p.address,
      'device': p.identity,
      if (_invite?.pin == p.pin) 'ticket': ?_invite?.ticket,
      'routed': _manual.contains(p.address),
    });
    changed();
  }

  void forget(String id) {
    _bridge?.send({'kind': 'forget', 'id': id});
    final p = paired.remove(id);
    // Discovery lists it again if it really is nearby.
    seen.remove(id);
    if (p != null) {
      p.token = null;
      p.trusted = false;
      p.lastSeen = null;
      _manual.removeAll(p.known);
      _forgotten[id] = DateTime.now();
      if (p.desktop && p.known.isNotEmpty) {
        recent
          ..removeWhere((r) => r.id == id)
          ..insert(0, p);
        if (recent.length > maxRecent) recent.removeLast();
        _saveRecent();
      }
    }
    unawaited(_save());
    changed();
  }

  void _saveRecent() => _prefs.setStringList(_recentStore, [
    for (final p in recent) jsonEncode(p.remembered),
  ]).ignore();

  void removeRecent(String id) {
    final count = recent.length;
    recent.removeWhere((p) => p.id == id);
    if (recent.length == count) return;
    _saveRecent();
    changed();
  }

  /// Asks an unpaired computer again. Both sides still compare the numbers.
  /// A public address needs a new code from the host.
  bool pairAgain(LanPeer p) => addAddresses(p.known, expected: p);

  bool retryAddress() {
    final failure = addressFailure;
    return failure != null &&
        addAddresses(
          failure.addresses,
          expected: _expected,
          invite: _invite,
        );
  }

  void rename(String id, String name) {
    paired[id]?.alias = name;
    unawaited(_save());
    changed();
  }

  bool _requireApproval = false;
  set requireApproval(bool value) {
    if (_requireApproval == value) return;
    _requireApproval = value;
    for (final peer in paired.values) {
      _authorizePair(peer);
    }
  }

  // A binding is issued by the local helper for a saved or newly confirmed
  // pair. A discovery result alone must never grant access.
  void _authorizePair(LanPeer peer) {
    if (peer.token == null || paired[peer.id] != peer) return;
    _bridge?.send({'kind': 'auto', 'id': peer.id, 'allow': !_requireApproval});
  }

  Future<void> _save() async {
    if (!await _prefs.setStringList(_store, [
          for (final p in paired.values) jsonEncode(p.saved),
        ]) &&
        !_closed) {
      failed = true;
      changed();
    }
  }

  /// Opening the pairing address lets a recently refused device ask again.
  void showCode(bool value) {
    _codeOpen = value;
    _ticketRenewal?.cancel();
    if (value) {
      // The helper drops a ticket after five minutes.
      _ticketRenewal = Timer(
        const Duration(minutes: 4),
        () => showCode(true),
      );
    }
    _bridge?.send({'kind': 'show-code', 'allow': value});
  }

  void setAllowPublic(bool value) {
    if (!ready) return;
    allowPublic = value;
    if (!value) _ticket = null;
    _bridge?.send({'kind': 'public', 'allow': value});
    _prefs.setBool(_publicStore, value).ignore();
    changed();
  }

  void setVisible(bool value) {
    if (!ready) return;
    visible = value;
    _bridge?.send({'kind': 'visible', 'visible': value});
    _prefs.setBool(_share, value).ignore();
    changed();
    unawaited(_discover());
  }

  Future<void> _stopDiscovery() async {
    _epoch++;
    _searchFeedback?.cancel();
    final prev = _search, ad = _ad;
    _search = null;
    _ad = null;
    if (prev != null) await nsd.stopDiscovery(prev).catchError((Object _) {});
    if (ad != null) await nsd.unregister(ad).catchError((Object _) {});
  }

  Future<void> _discover() async {
    final stop = _stopDiscovery();
    final epoch = _epoch;
    bool current() => !_closed && _foreground && ready && _epoch == epoch;
    if (!current()) return stop;
    discoverFailed = false;
    // Allow a retry if the platform never acknowledges a discovery request.
    _searchFeedback = Timer(const Duration(seconds: 9), changed);
    changed();
    await stop;
    if (!current()) return;
    _probe();
    if (port > 0) {
      try {
        final ips = await NetworkInterface.list(type: InternetAddressType.IPv4);
        if (!current()) return;
        final adapters = [
          for (final i in ips)
            for (final a in i.addresses) (i.name, a.address),
        ];
        _addresses
          ..clear()
          ..addAll([for (final ip in lanAddressOrder(adapters)) '$ip:$port']);
        _public
          ..clear()
          ..addAll([
            for (final ip in lanPublicAddresses(adapters)) '$ip:$port',
          ]);
        changed();
        if (visible || paired.isNotEmpty) {
          final reg = await nsd.register(
            nsd.Service(name: 'OpenRemote-$port', type: _type, port: port),
          );
          if (!current()) {
            await nsd.unregister(reg);
            return;
          }
          _ad = reg;
        }
      } catch (_) {
        if (!current()) return;
        discoverFailed = true;
      }
    }
    if (!current()) return;
    try {
      final d = await nsd.startDiscovery(
        _type,
        ipLookupType: nsd.IpLookupType.v4,
      );
      if (!current()) {
        await nsd.stopDiscovery(d);
        return;
      }
      _search = d;
      d.addListener(_probe);
      _probe();
    } catch (_) {
      if (!current()) return;
      discoverFailed = true;
    }
    if (!current()) return;
    // Discovery keeps listening. Only show progress for the initial replies,
    // never for background probes or subsequent service updates.
    if (searching) {
      _searchFeedback?.cancel();
      if (!discoverFailed) {
        _searchFeedback = Timer(const Duration(seconds: 1), changed);
      }
    }
    changed();
  }

  void refresh() {
    if (_closed || !_foreground || searching) return;
    if (active) {
      unawaited(_discover());
    } else {
      unawaited(_launch());
    }
  }

  /// Accepts a typed address or a pasted pairing link.
  bool addAddress(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'openremote') return addAddresses([raw]);
    final invite = LanInvite.parse(uri);
    return invite != null && addInvite(invite);
  }

  bool addInvite(LanInvite invite) =>
      addAddresses(invite.addresses, invite: invite);

  static bool _isPublic(String address) =>
      isPublicPairingAddress(address.split(':').first);

  // Without its code an unpaired public address is of no use.
  void _dropInvite() {
    _invite = null;
    _manual.removeWhere(_isPublic);
  }

  /// Try every address of one host at once. Only the network decides which of
  /// a computer's adapters this device can reach. The first answer wins.
  bool addAddresses(
    List<String> raw, {
    LanPeer? expected,
    LanInvite? invite,
  }) {
    final valid = <String>{};
    for (final text in raw.take(maxQrPairingAddresses)) {
      final parts = text.trim().split(':');
      if (parts.length != 2 ||
          !isQrPairingAddress(parts.first) &&
              !(invite?.open == true && isPublicPairingAddress(parts.first))) {
        continue;
      }
      final value = int.tryParse(parts.last) ?? 0;
      if (value <= 0 || value > 65535) continue;
      final address = '${parts.first}:$value';
      if (!_addresses.contains(address) && !_public.contains(address)) {
        valid.add(address);
      }
    }
    if (valid.isEmpty) return false;
    _dropInvite();
    _invite = invite?.open == true ? invite : null;
    while (_manual.isNotEmpty && _manual.length + valid.length > 16) {
      _manual.remove(_manual.first);
    }
    _manual.addAll(valid);
    _expected = expected;
    _requested = valid.toList();
    _unanswered = {...valid};
    _requestReason = null;
    _addressTimeout?.cancel();
    // The helper reports a failure sooner. This covers a lost reply.
    _addressTimeout = Timer(const Duration(seconds: 25), () {
      if (_closed) return;
      _failRequest(_requestReason ?? 'slow');
      changed();
    });
    addressFailure = null;
    changed();
    _probe();
    return true;
  }

  void _endRequest() {
    _requested = const [];
    _unanswered = const {};
    _addressTimeout?.cancel();
  }

  /// Reports whether every address failed, which ends the request.
  bool _addressFailed(String? address, String? reason) {
    if (!_unanswered.remove(address)) return false;
    // Report the reason that got closest to the host.
    const order = ['offline', 'refused', 'slow', 'changed', 'closed'];
    if (order.indexOf(reason ?? '') >= order.indexOf(_requestReason ?? '')) {
      _requestReason = reason;
    }
    if (_unanswered.isNotEmpty) return false;
    _failRequest(_requestReason);
    return true;
  }

  void _failRequest(String? reason) {
    addressFailure = (addresses: _requested, reason: reason);
    _manual.removeWhere(_isPublic);
    _endRequest();
    pairingFailed?.call(reason);
  }

  void cancelAddress() {
    _manual.removeAll(_requested);
    _dropInvite();
    _endRequest();
    changed();
  }

  void _probe() {
    if (!_foreground || _closed || !ready) return;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 26));
    final expired = seen.values
        .where((p) => p.lastSeen == null || p.lastSeen!.isBefore(cutoff))
        .toList();
    for (final p in expired) {
      seen.remove(p.id);
      p.lastSeen = null;
    }
    if (expired.isNotEmpty) changed();
    // Only an address the user entered, or one of a paired device, may lead
    // outside the local network. Discovery results never do.
    final routed = {
      ..._manual,
      for (final p in paired.values)
        if (p.online) p.address! else ...p.known,
    }..removeAll(_addresses)..removeAll(_public);
    final targets = {
      ...routed,
      for (final svc in _search?.services ?? const <nsd.Service>[])
        if (svc.port != null)
          for (final a in svc.addresses ?? const <InternetAddress>[])
            if (isQrPairingAddress(a.address)) '${a.address}:${svc.port}',
    }..removeAll(_addresses);
    for (final address in targets.take(48)) {
      _bridge?.send({
        'kind': 'probe',
        'address': address,
        'routed': routed.contains(address),
        if (_invite case final invite? when _requested.contains(address)) ...{
          'ticket': invite.ticket,
          'device': {'pin': invite.pin},
        },
      });
    }
  }

  @visibleForTesting
  void receive(LanJson event) => _receive(event);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!FilesProcess.mobile) return;
    if (state == AppLifecycleState.paused) {
      _foreground = false;
      unawaited(_stopDiscovery());
    }
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      _bridge?.send(const {'kind': 'resume'});
      refresh();
    }
  }

  void dispose() {
    _closed = true;
    _addressTimeout?.cancel();
    _ticketRenewal?.cancel();
    _cancelPending();
    _poll?.cancel();
    _retry?.cancel();
    _path?.cancel().ignore();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_stopDiscovery());
    _bridge?.stop();
    _bridge = null;
  }
}
