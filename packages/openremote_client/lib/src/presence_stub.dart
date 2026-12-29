// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'http_client_stub.dart';

/// Browsers are not devices of the account: no presence.
class PresenceConnection {
  PresenceConnection reconnect() => this;
  void setDisplayReady(bool ready) {}
  void setLanBusy(bool busy) {}

  void close() {}
}

PresenceConnection? openPresence(Uri origin, String token, Map<String, Object> device,
        bool Function(String host) isPrivateHost, ProxySettings proxy, void Function(bool online)? onState, void Function()? onDevicesChanged, void Function(String requestId)? onListApps,
        void Function(Object? tool)? onDeviceTool, void Function(Object? invite)? onDisplayInvite, bool displayReady,
        Future<Map<String, Object>> Function()? refreshDevice, [void Function(Object?)? onDeviceUpdate, void Function()? onNotificationsChanged,
        Future<String> Function(String, String, String, String)? onTakeover, void Function(String)? onTakeoverEnded]) =>
    null;
