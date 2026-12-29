// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:openremote_client/openremote_client.dart';

typedef DeviceToolHelper = ({String path, Map<String, String> environment});
typedef DeviceToolRunner = Future<String> Function(
  DeviceToolHelper,
  Map<String, Object>,
);

class DeviceToolsRuntime {
  DeviceToolsRuntime(
    OpenRemoteClient client,
    Future<bool> Function(IncomingDeviceTool) approve,
    void Function(String) error, [
    DeviceToolRunner? run,
  ]);

  Future<List<Map<String, Object>>?> prepare() async => null;
  Future<void> handle(IncomingDeviceTool request) async {}
  Future<void> localPower(String op, bool Function() current) async =>
      throw UnsupportedError(op);
  void stop() {}

  Future<DevicePortMapping> openMapping(
    String device,
    int local,
    int remote,
  ) async => throw UnsupportedError('Port mapping requires the desktop app');
}

abstract class DevicePortMapping {
  int get localPort;
  Future<void> get done;
  Future<void> close();
}
