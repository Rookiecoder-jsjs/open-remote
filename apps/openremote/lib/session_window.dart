// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppExitResponse;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'awdl_notice.dart';
import 'chrome.dart';
import 'ctl/session_control.dart';
import 'device_update_ui.dart';
import 'file_transfer/file_transfer_page.dart';
import 'file_transfer/file_transfer_service.dart';
import 'file_transfer/file_transfer_window.dart';
import 'file_transfer/transfer_locations.dart';
import 'logging/app_logger.dart';
import 'mock.dart';
import 'pages/assist_recents.dart';
import 'pages/notifications.dart';
import 'pages/phone_session.dart';
import 'pages/device_tool_actions.dart';
import 'pages/device_tools.dart';
import 'pages/remote_screen.dart';
import 'process_session_window.dart';
import 'strings.dart';
import 'pages/session.dart';
import 'pages/terminal_page.dart';
import 'pages/terminal_sessions.dart';
import 'pages/session/app_launcher.dart';
import 'pages/session/desktop_layout.dart';
import 'pages/session/session_ipc_protocol.dart';
import 'pages/session/session_ipc_transport.dart';
import 'pages/session/session_preferences.dart';
import 'pages/session/session_diagnostics.dart';
import 'pages/session/session_viewport_page.dart';
import 'state.dart';
import 'utility_windows.dart';

/// macOS uses a separate Flutter engine in the main process. Windows
/// uses a separate process to isolate Flutter's ANGLE/D3D11 state.
bool get sessionWindowsSupported =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.macOS || ProcessSessionWindows.supported);

/// The session arguments when this engine runs a session window.
Map<String, dynamic>? sessionWindowArguments(List<String> args) {
  if (args.length < 3 || args[0] != 'multi_window') return null;
  try {
    final decoded = jsonDecode(args[2]);
    if (decoded is Map<String, dynamic> &&
        const {
          'session',
          'viewport',
          'files',
          'terminal',
          'notifications',
        }.contains(decoded['type'])) {
      return decoded;
    }
  } catch (_) {}
  return null;
}

String? _deviceIdOf(String arguments) {
  try {
    final decoded = jsonDecode(arguments);
    if (decoded is Map && decoded['type'] == 'session') {
      return decoded['device'] as String?;
    }
  } catch (_) {}
  return null;
}

final _inlineSessions = <(AppState, String), (MaterialPageRoute<void>, SessionAppLauncher)>{};

/// Opens (or brings forward) the session window for [device]. Falls back to
/// a full-screen page on phones, the web and in tests.
///
/// [view]: 观看模式, the remote screen only (no mouse or keyboard). An open
/// window for the device is brought forward as it is.
Future<void> openRemoteSession(
  BuildContext context,
  MockDevice device, {
  bool view = false,
  QuickLaunchApp? launchApp,
}) async {
  if (!device.supportsRemoteControl) return;
  if (AWDLGuide.supported) {
    await AWDLGuide.beforeSession(context);
    if (!context.mounted) return;
  }
  final connectionClock = SessionDiagnostics.enabled ? (Stopwatch()..start()) : null;
  final g = AppScope.of(context);
  final appearance = g.appearance;
  final phone = context.or.metrics.isMobileLayout;
  final remote = remoteTargetFor(g, device, view: view, launchApp: launchApp);
  if (remote == null && (g.connected || g.supportsLan)) {
    showOUToast(
      context,
      g.lanOnly(device.id)
          ? S.of(context).lanFailure
          : S.of(context).remoteFailed,
    );
    return;
  }
  final preferenceHost = SessionPreferenceHost.device(
    remote?.isLan == true ? 'openremote://lan' : g.server,
    device.id,
  );
  if (ProcessSessionWindows.supported) {
    final opened = await _openProcessSession(context, device.id, {
      'type': 'session',
      'device': device.id,
      'preferenceServer': preferenceHost.server,
      'name': device.name,
      'seed': device.seed,
      'wallpaper': ?switch (g.wallpaperOf(device)) {
        final b? => base64Encode(b),
        null => null,
      },
      ..._appearanceArguments(appearance),
      ...?remote?.toArguments(),
    }, launchApp: launchApp);
    if (opened && ProcessSessionWindows.devices.contains(device.id)) {
      g.controllingId = device.id;
    }
    return;
  }
  if (sessionWindowsSupported && !phone) {
    try {
      for (final w in await WindowController.getAll()) {
        if (_deviceIdOf(w.arguments) == device.id) {
          await w.invokeMethod<void>('reopen');
          if (launchApp != null) {
            try {
              await w.invokeMethod<void>('launchApp', {
                'appId': launchApp.appId,
                'name': launchApp.name,
              });
            } catch (_) {
              if (context.mounted) {
                showOUToast(context, S.of(context).launchStatus(launchApp.name, 'unavailable'));
              }
            }
          }
          await w.show();
          g.controllingId = device.id;
          return;
        }
      }
      await WindowController.create(
        WindowConfiguration(
          hiddenAtLaunch: true,
          arguments: jsonEncode({
            'type': 'session',
            'device': device.id,
            'preferenceServer': preferenceHost.server,
            'name': device.name,
            'seed': device.seed,
            // Shown as the remote desktop until the screen streams (≤96 KiB).
            'wallpaper': ?switch (g.wallpaperOf(device)) {
              final b? => base64Encode(b),
              null => null,
            },
            ..._appearanceArguments(appearance),
            ...?remote?.toArguments(),
          }),
        ),
      );
      g.controllingId = device.id;
      return;
    } on MissingPluginException {
      // Plugin missing (e.g. a runner without it): use the page instead.
    } on PlatformException {
      // Same.
    }
  }
  if (!context.mounted) return;
  final key = (g, device.id);
  final existing = _inlineSessions[key];
  if (existing != null && existing.$1.isActive) {
    SessionControl.reopen(device.id);
    if (launchApp != null) existing.$2.request(launchApp);
    existing.$1.navigator?.popUntil((route) => identical(route, existing.$1));
    return;
  }
  final launcher = SessionAppLauncher(initial: remote?.launchApp);
  final route = MaterialPageRoute<void>(
    builder: (ctx) => SessionUpdateGate(
      target: remote,
      client: g.client,
      onExit: () => Navigator.of(ctx).removeRoute(ModalRoute.of(ctx)!),
      builder: (_, connection) => phone
          ? PhoneSessionPage(
              connection: connection,
              connectionClock: connectionClock,
              deviceName: device.name,
              seed: device.seed,
              wallpaper: g.wallpaperOf(device),
              remote: remote,
              preferenceHost: preferenceHost,
              viewOnly: view,
              launcher: launcher,
              onFiles:
                  device.remote?.filesOnline == true &&
                      supportsFileTarget(remote)
                  ? (context, relayOnly) => openDeviceFiles(
                      context,
                      device,
                      relayOnly: relayOnly,
                    )
                  : null,
              onRestart: device.remote?.tools == true
                  ? (context) =>
                        runDeviceTool(context, device, DeviceTool.restart)
                  : null,
              onShutdown: device.remote?.tools == true
                  ? (context) =>
                        runDeviceTool(context, device, DeviceTool.shutdown)
                  : null,
            )
          : Scaffold(
              body: SessionPreviewPage(
                connection: connection,
                deviceName: device.name,
                seed: device.seed,
                wallpaper: g.wallpaperOf(device),
                connecting: true,
                remote: remote,
                preferenceHost: preferenceHost,
                launcher: launcher,
                onFiles: supportsFileTarget(remote)
                    ? (target, relayOnly) => openFileTransfer(
                        ctx,
                        target: target,
                        relayOnly: relayOnly,
                        deviceName: device.name,
                        appearance: _appearanceArguments(appearance),
                      )
                    : null,
                onExit: () =>
                    Navigator.of(ctx).removeRoute(ModalRoute.of(ctx)!),
              ),
            ),
    ),
  );
  _inlineSessions[key] = (route, launcher);
  try {
    await Navigator.of(context, rootNavigator: true).push(route);
    await route.completed;
  } finally {
    if (identical(_inlineSessions[key]?.$1, route)) _inlineSessions.remove(key);
    launcher.dispose();
  }
}

String? _terminalDeviceOf(String arguments) {
  try {
    final decoded = jsonDecode(arguments);
    if (decoded is Map && decoded['type'] == 'terminal') {
      return decoded['device'] as String?;
    }
  } catch (_) {}
  return null;
}

final _terminalListListeners = <String, Set<VoidCallback>>{};

/// Notifies an open in-window terminal session list for [deviceId] to refresh
/// when a standalone terminal console window renames, ends, or deletes a session.
void notifyTerminalListRefresh(String deviceId) {
  final listeners = _terminalListListeners[deviceId]?.toList();
  if (listeners == null) return;
  for (final listener in listeners) {
    listener();
  }
}

Future<void> _broadcastMainTerminalRefresh(String deviceId) async {
  final prefix = 'terminal:$deviceId:';
  if (ProcessSessionWindows.supported) {
    final futures = <Future<void>>[];
    for (final key in ProcessSessionWindows.allWindowKeys.toList()) {
      if (!key.startsWith(prefix)) continue;
      futures.add(
        ProcessSessionWindows.invoke(key, 'terminal.refresh')
            .then((_) {}, onError: (Object _) {}),
      );
    }
    await Future.wait(futures);
    return;
  }
  if (!sessionWindowsSupported) return;
  try {
    for (final w in await WindowController.getAll()) {
      if (w.arguments.isEmpty) continue;
      if (_terminalDeviceOf(w.arguments) != deviceId) continue;
      try {
        await w.invokeMethod<void>('terminal.refresh');
      } catch (_) {}
    }
  } catch (_) {}
}

Future<bool> _terminateMainTerminalWindow(String deviceId, String sessionId) async {
  final key = ProcessSessionWindows.terminalKey({
    'device': deviceId,
    'terminalId': sessionId,
    'history': false,
  });
  if (ProcessSessionWindows.supported) {
    if (!ProcessSessionWindows.isOpen(key)) return false;
    try {
      return (await ProcessSessionWindows.invoke(key, 'terminal.terminate', sessionId)) == true;
    } catch (_) {
      return false;
    }
  }
  if (!sessionWindowsSupported) return false;
  try {
    for (final w in await WindowController.getAll()) {
      if (w.arguments.isEmpty) continue;
      final Object? other;
      try {
        other = jsonDecode(w.arguments);
      } on FormatException {
        continue;
      }
      if (other is Map<String, dynamic> &&
          other['type'] == 'terminal' &&
          ProcessSessionWindows.terminalKey(other) == key) {
        return (await w.invokeMethod<bool>('terminal.terminate', sessionId)) == true;
      }
    }
  } catch (_) {}
  return false;
}

Future<void> openDeviceTerminal(
  BuildContext context,
  MockDevice device,
  RemoteTarget target, {
  VoidCallback? onDesktop,
}) async {
  final phone = context.or.metrics.isMobileLayout;
  if (phone) {
    await Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => TerminalPage(
          target: target,
          deviceName: terminalDeviceTitle(
            device.name,
            renamed: device.remote?.renamed == true,
          ),
          onDesktop: onDesktop,
        ),
      ),
    );
    return;
  }
  await showOUDialog<void>(
    context,
    builder: (_) => _DesktopTerminalSessionsDialog(
      device: device,
      target: target,
      onDesktop: onDesktop,
    ),
  );
}

class _DesktopTerminalSessionsDialog extends StatefulWidget {
  const _DesktopTerminalSessionsDialog({
    required this.device,
    required this.target,
    this.onDesktop,
  });

  final MockDevice device;
  final RemoteTarget target;
  final VoidCallback? onDesktop;

  @override
  State<_DesktopTerminalSessionsDialog> createState() =>
      _DesktopTerminalSessionsDialogState();
}

class _DesktopTerminalSessionsDialogState
    extends State<_DesktopTerminalSessionsDialog> {
  Future<Object?> Function(String, Object?)? _terminalCommand;

  @override
  void initState() {
    super.initState();
    _terminalListListeners
        .putIfAbsent(widget.device.id, () => <VoidCallback>{})
        .add(_refresh);
  }

  @override
  void dispose() {
    final set = _terminalListListeners[widget.device.id];
    set?.remove(_refresh);
    if (set != null && set.isEmpty) {
      _terminalListListeners.remove(widget.device.id);
    }
    super.dispose();
  }

  void _refresh() {
    unawaited(_terminalCommand?.call('terminal.refresh', null));
  }

  Future<void> _openConsole(TerminalSession item, bool history) async {
    if (!mounted) return;
    if (!sessionWindowsSupported) {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(
          builder: (_) => TerminalPage(
            target: widget.target,
            deviceName: widget.device.name,
            desktop: false,
            sessionId: item.id,
            sessionName: item.name,
            history: history,
            onDesktop: widget.onDesktop,
          ),
        ),
      );
      if (mounted) _refresh();
      return;
    }
    String? mainWindowId;
    if (!ProcessSessionWindows.supported) {
      try {
        mainWindowId = (await WindowController.fromCurrentEngine()).windowId;
      } catch (_) {}
    }
    if (!mounted) return;
    final appearance = AppScope.of(context).appearance;
    await _openTerminalWindow({
      'type': 'terminal',
      'device': widget.device.id,
      'name': widget.device.name,
      'terminalId': item.id,
      'terminalName': item.name,
      'history': history,
      if (mainWindowId != null && mainWindowId.isNotEmpty)
        'mainWindowId': mainWindowId,
      ..._appearanceArguments(appearance),
      ...widget.target.toArguments(),
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return ORDialog(
      title: s.termRemote,
      closeTooltip: s.close,
      width: 700,
      scrollBody: false,
      child: TerminalPage(
        target: widget.target,
        deviceName: widget.device.name,
        desktop: true,
        embedded: true,
        onDesktop: widget.onDesktop,
        bindWindow: (handler) => _terminalCommand = handler,
        onSessionsChanged: () =>
            _broadcastMainTerminalRefresh(widget.device.id),
        terminateWindow: (id) =>
            _terminateMainTerminalWindow(widget.device.id, id),
        openWindow: _openConsole,
      ),
    );
  }
}

Future<void> _openTerminalWindow(Map<String, Object?> args) async {
  final key = ProcessSessionWindows.terminalKey(args);
  if (ProcessSessionWindows.supported) {
    return ProcessSessionWindows.open(key, args);
  }
  for (final window in await WindowController.getAll()) {
    if (window.arguments.isEmpty) continue;
    final Object? other;
    try {
      other = jsonDecode(window.arguments);
    } on FormatException {
      continue;
    }
    if (other is Map<String, dynamic> &&
        other['type'] == 'terminal' &&
        ProcessSessionWindows.terminalKey(other) == key) {
      await window.show();
      return;
    }
  }
  await WindowController.create(WindowConfiguration(
    hiddenAtLaunch: true,
    arguments: jsonEncode(args),
  ));
}

Future<void> openDeviceFiles(
  BuildContext context,
  MockDevice device, {
  bool relayOnly = false,
}) async {
  final state = AppScope.of(context);
  final target = remoteTargetFor(state, device);
  if (!supportsFileTarget(target)) return;
  await openFileTransfer(
    context,
    target: target!,
    relayOnly: relayOnly,
    deviceName: device.name,
    appearance: _appearanceArguments(state.appearance),
  );
}

/// Prefer an authenticated local route. Only the account route carries an unlock owner.
RemoteTarget? remoteTargetFor(
  AppState g,
  MockDevice device, {
  bool view = false,
  QuickLaunchApp? launchApp,
}) {
  if (g.supportsLan &&
      g.useLan(device.id) &&
      device.remote != null &&
      !device.isThis) {
    return RemoteTarget(
      server: g.lan.origin,
      resolveServer: () => g.lan.origin,
      token: g.lan.access(device.id)!,
      source: g.client.device!.id,
      target: device.id,
      mode: view ? 'view' : 'control',
      platform: device.remote!.platform,
      launchApp: launchApp,
    );
  }
  if (g.lanOnly(device.id)) return null;
  final session = g.client.session;
  final source = g.client.device?.id;
  final server = g.client.server;
  if (!ORRemote.viewerSupported ||
      !g.connected ||
      session == null ||
      source == null ||
      server == null) {
    return null;
  }
  if (device.remote == null || device.isThis) return null;
  return RemoteTarget(
    server: server.toString(),
    token: session.token,
    source: source,
    target: device.id,
    unlockOwner: session.user,
    launchApp: launchApp,
    mode: view ? 'view' : 'control',
    relayOnly: g.preferRelay,
    platform: device.remote!.platform,
  );
}

/// A real cross-account remote assistance session to 9-digit [assistId].
RemoteTarget? assistTargetFor(
  AppState g, {
  required String assistId,
  String? verifyCode,
  bool useFavoriteCode = false,
  bool fromFavorite = false,
  bool saveFavoriteCode = false,
  bool view = false,
  String? platform,
}) {
  final session = g.client.session;
  final source = g.client.device?.id;
  final server = g.client.server;
  final normalized = normalizeAssistId(assistId);
  if (!ORRemote.viewerSupported ||
      !g.connected ||
      session == null ||
      source == null ||
      server == null) {
    return null;
  }
  if (!isValidAssistId(normalized)) return null;
  return RemoteTarget(
    server: server.toString(),
    token: session.token,
    source: source,
    assistTarget: normalized,
    verifyCode: verifyCode?.trim().isEmpty ?? true ? null : verifyCode!.trim(),
    useFavoriteCode: useFavoriteCode,
    fromFavorite: fromFavorite,
    saveFavoriteCode: saveFavoriteCode,
    mode: view ? 'view' : 'control',
    relayOnly: g.preferRelay,
    platform: platform,
  );
}

/// Opens (or brings forward) a remote assistance session for partner [assistId].
Future<void> openAssistSession(
  BuildContext context, {
  required String assistId,
  required String displayName,
  String? verifyCode,
  bool useFavoriteCode = false,
  bool fromFavorite = false,
  bool saveFavoriteCode = false,
  String? platform,
  bool view = false,
}) async {
  final g = AppScope.of(context);
  final appearance = g.appearance;
  final phone = context.or.metrics.isMobileLayout;
  final normalized = normalizeAssistId(assistId);
  final sessionKey = 'assist:$normalized';
  final knownDevice = g.devices
      .where((device) => device.remote?.assistId == normalized)
      .firstOrNull;
  final preferenceHost = knownDevice == null
      ? SessionPreferenceHost.assist(g.server, normalized)
      : SessionPreferenceHost.device(g.server, knownDevice.id);
  final seed = normalized.codeUnits.fold(0, (a, b) => a + b) % 6;
  final remote = assistTargetFor(
    g,
    assistId: normalized,
    verifyCode: verifyCode,
    useFavoriteCode: useFavoriteCode,
    fromFavorite: fromFavorite,
    saveFavoriteCode: saveFavoriteCode,
    view: view,
    platform: platform,
  );
  if (remote == null && (g.connected || g.supportsLan)) {
    final s = S.of(context);
    await showOUDialog<void>(
      context,
      builder: (context) => ORDialog(
        title: s.remoteFailed,
        closeTooltip: s.close,
        child: Text(s.assistViewerUnsupported),
      ),
    );
    return;
  }
  if (AWDLGuide.supported) {
    await AWDLGuide.beforeSession(context);
    if (!context.mounted) return;
  }
  if (ProcessSessionWindows.supported) {
    await _openProcessSession(context, sessionKey, {
      'type': 'session',
      'device': sessionKey,
      'preferenceServer': preferenceHost.server,
      'preferenceDevice': ?knownDevice?.id,
      'name': displayName,
      'seed': seed,
      ..._appearanceArguments(appearance),
      ...?remote?.toArguments(),
    });
    return;
  }
  if (phone) {
    if (!context.mounted) return;
    final history = AssistRecents(g.server, g.userName);
    await Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => PhoneSessionPage(
          onFirstFrame: () => unawaited(history.record(normalized)),
          deviceName: displayName,
          seed: seed,
          remote: remote,
          preferenceHost: preferenceHost,
          viewOnly: view,
        ),
      ),
    );
    return;
  }
  if (sessionWindowsSupported) {
    try {
      for (final w in await WindowController.getAll()) {
        if (_deviceIdOf(w.arguments) == sessionKey) {
          await w.show();
          return;
        }
      }
      await WindowController.create(
        WindowConfiguration(
          hiddenAtLaunch: true,
          arguments: jsonEncode({
            'type': 'session',
            'device': sessionKey,
            'preferenceServer': preferenceHost.server,
            'preferenceDevice': ?knownDevice?.id,
            'name': displayName,
            'seed': seed,
            ..._appearanceArguments(appearance),
            ...?remote?.toArguments(),
          }),
        ),
      );
      return;
    } on MissingPluginException {
      // Fall back to in-window session page.
    } on PlatformException {
      // Same.
    }
  }
  if (!context.mounted) return;
  await Navigator.of(context, rootNavigator: true).push(
    MaterialPageRoute<void>(
      builder: (ctx) => Scaffold(
        body: SessionUpdateGate(
          target: remote,
          client: g.client,
          onExit: () => Navigator.of(ctx).removeRoute(ModalRoute.of(ctx)!),
          builder: (_, connection) => SessionPreviewPage(
            connection: connection,
            deviceName: displayName,
            seed: seed,
            connecting: true,
            remote: remote,
            preferenceHost: preferenceHost,
            onFiles: supportsFileTarget(remote)
                ? (target, relayOnly) => openFileTransfer(
                    ctx,
                    target: target,
                    relayOnly: relayOnly,
                    deviceName: displayName,
                    appearance: _appearanceArguments(appearance),
                  )
                : null,
            onExit: () => Navigator.of(ctx).removeRoute(ModalRoute.of(ctx)!),
          ),
        ),
      ),
    ),
  );
}

Future<bool> _openProcessSession(
  BuildContext context,
  String device,
  Map<String, Object?> arguments, {
  QuickLaunchApp? launchApp,
}) async {
  try {
    await ProcessSessionWindows.open(device, arguments, launchApp: launchApp == null
        ? null
        : {'appId': launchApp.appId, 'name': launchApp.name});
    return true;
  } catch (error) {
    debugPrint('Could not open Windows session window: $error');
    if (context.mounted) {
      showOUToast(context, S.of(context).remoteFailed);
    }
    return false;
  }
}

Map<String, String> _appearanceArguments(ORAppearance a) => {
  'mode': a.themeMode.name,
  'lang': a.locale?.languageCode ?? 'system',
  'accent': a.accent.name,
};

/// Sends the main window's appearance (light/dark/system, accent, language)
/// to the open session windows whenever it changes, so they switch at once.
VoidCallback? syncSessionAppearance(ORAppearance appearance) {
  if (!sessionWindowsSupported) return null;
  void send() async {
    if (ProcessSessionWindows.supported) {
      for (final key in ProcessSessionWindows.allWindowKeys.toList()) {
        ProcessSessionWindows.invoke(key, 'appearance', _appearanceArguments(appearance)).ignore();
      }
      return;
    }
    try {
      for (final w in await WindowController.getAll()) {
        if (_deviceIdOf(w.arguments) == null &&
            filesWindowId(w.arguments) == null &&
            _terminalDeviceOf(w.arguments) == null &&
            !isUtilityWindow(w.arguments)) {
          continue;
        }
        try {
          await w.invokeMethod<void>(
            'appearance',
            _appearanceArguments(appearance),
          );
        } catch (_) {
          // The window is closing.
        }
      }
    } catch (_) {}
  }

  appearance.addListener(send);
  return () => appearance.removeListener(send);
}

/// Ends this device's session with [deviceId]: closes its session window.
Future<void> closeRemoteSession(AppState g, String deviceId) async {
  if (ProcessSessionWindows.supported) {
    try {
      await ProcessSessionWindows.invoke(deviceId, 'close').timeout(const Duration(seconds: 1));
    } catch (_) {
      // The child can close before it has time to reply.
    }
  } else if (sessionWindowsSupported) {
    try {
      for (final w in await WindowController.getAll()) {
        // The window closes before it could answer: don't wait for a reply.
        if (_deviceIdOf(w.arguments) == deviceId) {
          await w
              .invokeMethod<void>('close')
              .timeout(const Duration(seconds: 1), onTimeout: () {});
        }
      }
    } catch (_) {
      // Already closed.
    }
  }
  if (g.controllingId == deviceId) g.controllingId = null;
}

/// Device ids of the open session windows.
Future<List<String>> sessionWindowDevices() async {
  if (ProcessSessionWindows.supported) return ProcessSessionWindows.devices.toList();
  if (!sessionWindowsSupported) return const [];
  try {
    return [for (final w in await WindowController.getAll()) ?_deviceIdOf(w.arguments)];
  } catch (_) {
    return const [];
  }
}

/// Runs an `open-remote ctl` session command in [deviceId]'s session window.
/// The request and reply cross engines as JSON text.
Future<Object?> sessionWindowControl(String deviceId, Map<String, Object?> request) async {
  String? reply;
  if (ProcessSessionWindows.supported) {
    try {
      reply = await ProcessSessionWindows.invoke(deviceId, 'ctl', jsonEncode(request)) as String?;
    } on StateError {
      throw CtlError('会话窗口没有回应');
    }
  } else {
    for (final w in await WindowController.getAll()) {
      if (_deviceIdOf(w.arguments) != deviceId) continue;
      reply = await w.invokeMethod<String>('ctl', jsonEncode(request));
      break;
    }
  }
  final decoded = jsonDecode(reply ?? '{}') as Map<String, dynamic>;
  if (decoded['ok'] != true) throw CtlError(decoded['error'] as String? ?? '会话窗口没有回应');
  return decoded['result'];
}

Future<String> _answerControl(Object? arguments) async {
  try {
    final request = (jsonDecode(arguments as String) as Map).cast<String, Object?>();
    return jsonEncode({'ok': true, 'result': await SessionControl.handle(request)});
  } catch (e) {
    return jsonEncode({'ok': false, 'error': e is CtlError ? e.message : '$e'});
  }
}

/// Keeps [AppState.controllingId] in step with the open session windows
/// (the user may close one with its own close button).
StreamSubscription<void>? watchSessionWindows(AppState g) {
  if (!sessionWindowsSupported) return null;
  Future<void> sync() async {
    try {
      final open = (await sessionWindowDevices())
          .where((id) => !id.startsWith('assist:')).toSet();
      final current = g.controllingId;
      if (current != null && !open.contains(current)) {
        g.controllingId = open.isEmpty ? null : open.first;
      }
    } catch (_) {}
  }

  final changes = ProcessSessionWindows.supported
      ? ProcessSessionWindows.changes : onWindowsChanged;
  return changes.listen((_) => sync());
}

/// Root of a session window.
class SessionWindowApp extends StatefulWidget {
  const SessionWindowApp({super.key, required this.arguments});
  final Map<String, dynamic> arguments;

  @override
  State<SessionWindowApp> createState() => _SessionWindowAppState();
}

class _SessionWindowAppState extends State<SessionWindowApp> {
  bool get _isViewport => widget.arguments['type'] == 'viewport';
  bool get _isTerminal => widget.arguments['type'] == 'terminal';
  bool get _terminalList => _isTerminal && widget.arguments['terminalId'] == null;
  bool get _isFiles => widget.arguments['type'] == 'files';
  bool get _isNotifications => widget.arguments['type'] == 'notifications';
  late final String? _mainWindowId = widget.arguments['mainWindowId'] as String?;
  String? _selfWindowId;
  bool Function(String method, Object? arguments)? _sessionIpcHandler;
  final _viewportPageKey = GlobalKey<SessionViewportPageState>();
  MultiWindowIpcTransport? _viewportTransport;
  IpcSessionClient? _viewportClient;
  late List<ServerNotification> _notifications =
      parseNotificationsPayload(widget.arguments['notifications']);
  late Set<String> _readNotificationIds =
      parseReadIdsPayload(widget.arguments['readIds']);
  late bool _notificationsLoggedIn = widget.arguments['loggedIn'] != false;
  late final _target = RemoteTarget.fromArguments(widget.arguments);
  late final _preferenceHost = _windowPreferenceHost();
  late final _launcher = SessionAppLauncher(initial: _target?.launchApp);
  FileTransferService? _files;
  StreamSubscription<void>? _fileWindowClosing;
  StreamSubscription<void>? _windowCloseRequested;
  AppLifecycleListener? _processLifecycle;
  ORPlatformProfile? _nativeProfile;
  bool get _hasNativeBackdrop => _nativeProfile?.nativeBackdrop == true;
  late final ORNativeBlurController? _blurController =
      !kIsWeb &&
              defaultTargetPlatform == TargetPlatform.macOS &&
              !_isTerminal &&
              !_isFiles &&
              !_isNotifications
          ? ORNativeBlurController(
              onPanels: (panels) => unawaited(
                OpenRemoteNative.setBlurPanels([
                  for (final p in panels) p.toMap(),
                ]),
              ),
            )
          : null;
  Future<Object?> Function(String, Object?)? _terminalCommand;
  String get _name => widget.arguments['name'] as String? ?? 'Remote';

  SessionPreferenceHost? _windowPreferenceHost() {
    final server = widget.arguments['preferenceServer'] as String? ?? '';
    if (widget.arguments['preferenceDevice'] case final String device) {
      return SessionPreferenceHost.device(server, device);
    }
    final host = SessionPreferenceHost.fromTarget(_target);
    if (host != null) return host;
    final id = widget.arguments['device'];
    if (id is! String || id.isEmpty) return null;
    return id.startsWith('assist:')
        ? SessionPreferenceHost.assist(server, id.substring('assist:'.length))
        : SessionPreferenceHost.device(server, id);
  }

  late final Uint8List? _wallpaper = () {
    final v = widget.arguments['wallpaper'];
    if (v is! String) return null;
    try {
      return base64Decode(v);
    } catch (_) {
      return null;
    }
  }();

  @override
  void initState() {
    super.initState();
    if (ProcessSessionWindows.child != null) {
      _processLifecycle = AppLifecycleListener(onExitRequested: _prepareProcessExit);
    }
    if (!_isTerminal && !_isFiles && !_isNotifications && _target != null) {
      _windowCloseRequested = OpenRemoteNative.windowCloseRequested.listen((_) {
        unawaited(_handleNativeCloseRequest());
      });
    }
    if (_isViewport) {
      final sessionId = widget.arguments['sessionId'] as String? ?? '';
      final viewportId = widget.arguments['viewportId'] as String? ?? 'display:1';
      final kind = ViewportKind.fromWire(widget.arguments['kind']);
      final slot = (widget.arguments['slot'] as num?)?.toInt() ?? 0;
      final epoch = (widget.arguments['epoch'] as num?)?.toInt() ?? 0;
      final token = widget.arguments['streamToken'] as String?;
      final title = widget.arguments['title'] as String? ?? _name;
      final transport = MultiWindowIpcTransport(
        peerWindowId: _mainWindowId ?? '',
        senderId: viewportId,
      );
      _viewportTransport = transport;
      _viewportClient = IpcSessionClient(
        sessionId: sessionId,
        viewportId: viewportId,
        kind: kind,
        slot: slot,
        epoch: epoch,
        transport: transport,
        initialShared: SessionSharedState(
          sessionId: sessionId,
          deviceName: _name,
          isLive: true,
          controlsReady: true,
        ),
        initialViewport: WindowViewportState(
          viewportId: viewportId,
          kind: kind,
          slot: slot,
          epoch: epoch,
          title: title,
          streamToken: token,
        ),
        onSessionClosed: (_) {
          unawaited(
            _viewportPageKey.currentState?.closeFromHost() ??
                OpenRemoteNative.closeWindow(),
          );
        },
      );
    }
    if (_isFiles && _target != null) {
      _files = FileTransferService(
        _target,
        relayOnly: widget.arguments['relayOnly'] == true,
        localStart: TransferLocations.ensureReceiveFolder,
      );
      unawaited(_files!.connect());
      _fileWindowClosing = OpenRemoteNative.windowClosing.listen((_) => _stopFiles());
    }
    unawaited(_show());
  }

  final _navigator=GlobalKey<NavigatorState>();
  final _closeGuard=SessionCloseGuard();
  bool _externalClose=false;

  Future<bool> _confirmClose() async {
    final context = _navigator.currentState?.overlay?.context;
    if (context == null) return false;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return await showOUDialog<bool>(
          context,
          builder: (ctx) => ORDialog(
            title: zh ? '断开远程会话？' : 'Disconnect session?',
            width: 360,
            actions: [
              ORButton(
                label: zh ? '取消' : 'Cancel',
                variant: ORButtonVariant.ghost,
                onPressed: () => Navigator.pop(ctx, false),
              ),
              ORButton(
                label: zh ? '断开' : 'Disconnect',
                variant: ORButtonVariant.primary,
                onPressed: () => Navigator.pop(ctx, true),
              ),
            ],
            child: Text(
              zh
                  ? '关闭主窗口会同时关闭所有独立窗口。'
                  : 'Closing the main window closes all detached windows.',
              style: ctx.or.text.body.copyWith(color: ctx.or.colors.textSecondary),
            ),
          ),
        ) ??
        false;
  }

  Future<void> _handleNativeCloseRequest() async {
    if (_externalClose || _target == null) {
      await OpenRemoteNative.closeWindow();
      return;
    }
    if (await _closeGuard.request(_confirmClose)) {
      await OpenRemoteNative.closeWindow();
    }
  }

  Future<AppExitResponse> _prepareProcessExit() async {
    if (!_externalClose && !_isTerminal && !_isFiles && !_isNotifications && _target!=null &&
        !await _closeGuard.request(_confirmClose)) { return AppExitResponse.cancel; }
    final target = _target;
      // Native title-bar close and Alt+F4 do not go through the main window.
      ProcessSessionWindows.child?.invoke('closing').ignore();
    if (!_isTerminal && target != null) {
      try {
        await AppLogger.closeSession();
        await SessionControl.stopViewer(target.target).timeout(const Duration(seconds: 2));
      } catch (_) {
        // Native window destruction also cleans up the viewer.
      }
    }
    return AppExitResponse.exit;
  }

  void _stopFiles() {
    _files?.dispose();
    _files = null;
  }

  @override
  void dispose() {
    _viewportClient?.dispose();
    _viewportClient = null;
    _viewportTransport = null;
    _blurController?.dispose();
    _processLifecycle?.dispose();
    _fileWindowClosing?.cancel().ignore();
    _windowCloseRequested?.cancel().ignore();
    _stopFiles();
    _launcher.dispose();
    super.dispose();
  }

  /// macOS traffic lights or Windows caption buttons in the session bar.
  bool _immersive = false;

  // Appearance, from the window arguments and then the main window.
  late ThemeMode _mode =
      ThemeMode.values
          .where((e) => e.name == widget.arguments['mode'])
          .firstOrNull ??
      (widget.arguments['dark'] == true ? ThemeMode.dark : ThemeMode.system);
  late ORAccent _accent =
      ORAccent.values
          .where((e) => e.name == widget.arguments['accent'])
          .firstOrNull ??
      ORAccent.values.first;
  late String _lang = widget.arguments['lang'] as String? ?? 'zh';
  bool? _nativeDark;

  void _applyAppearance(Object? arguments) {
    if (arguments is! Map || !mounted) return;
    final nextMode =
        ThemeMode.values
            .where((e) => e.name == arguments['mode'])
            .firstOrNull ??
        _mode;
    final nextAccent =
        ORAccent.values
            .where((e) => e.name == arguments['accent'])
            .firstOrNull ??
        _accent;
    final nextLang = arguments['lang'] as String? ?? _lang;
    setState(() {
      _mode = nextMode;
      _accent = nextAccent;
      _lang = nextLang;
    });
  }

  /// Keeps the native window (macOS title bar, traffic lights) in the same
  /// light/dark as the content.
  void _syncNativeDark(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    if (dark == _nativeDark) return;
    _nativeDark = dark;
    unawaited(OpenRemoteNative.setDark(dark));
  }

  void _applyNotifications(Object? arguments) {
    if (arguments is! Map || !mounted) return;
    setState(() {
      _loggedInOrKeep(arguments['loggedIn']);
      if (arguments.containsKey('notifications')) {
        _notifications = parseNotificationsPayload(arguments['notifications']);
      }
      if (arguments.containsKey('readIds')) {
        _readNotificationIds = parseReadIdsPayload(arguments['readIds']);
      }
    });
  }

  void _loggedInOrKeep(Object? value) {
    if (value is bool) _notificationsLoggedIn = value;
  }

  Future<Object?> _sendMainAction(
    String method, [
    Object? arguments,
  ]) async {
    final child = ProcessSessionWindows.child;
    if (child != null) {
      try {
        return await child.invoke(method, arguments);
      } catch (_) {
        return null;
      }
    }
    final mainId = _mainWindowId;
    if (mainId == null || mainId.isEmpty) return null;
    try {
      return await WindowController.fromWindowId(
        mainId,
      ).invokeMethod<Object?>(method, arguments);
    } catch (_) {
      return null;
    }
  }

  void _markNotificationRead(String id) {
    if (id.isEmpty) return;
    if (!_readNotificationIds.contains(id)) {
      setState(() => _readNotificationIds = {..._readNotificationIds, id});
    }
    unawaited(_sendMainAction('notifications.markRead', {'id': id}));
  }

  void _markAllNotificationsRead() {
    if (_notifications.isEmpty) return;
    setState(
      () => _readNotificationIds = {
        ..._readNotificationIds,
        for (final n in _notifications) n.id,
      },
    );
    unawaited(_sendMainAction('notifications.markAllRead'));
  }

  Future<Object?> _handleWindowMethod(String method, Object? arguments) async {
    if (method == 'session.ipc') {
      if (_isViewport) {
        return _viewportTransport?.handleIncoming(arguments) ?? false;
      }
      return _sessionIpcHandler?.call(method, arguments) ?? false;
    }
    if (method == 'appearance') _applyAppearance(arguments);
    if (method == 'notifications') _applyNotifications(arguments);
    if (method == 'close') {
      _externalClose = true;
      if (_isTerminal) unawaited(_terminalCommand?.call('terminal.close', null));
      await AppLogger.closeSession();
      if (_isViewport) {
        unawaited(
          _viewportPageKey.currentState?.closeFromHost() ??
              OpenRemoteNative.closeWindow(),
        );
      } else {
        unawaited(OpenRemoteNative.closeWindow());
      }
    }
    if (method == 'reopen' && _target != null) {
      SessionControl.reopen(_target.target);
    }
    if (method == 'show') await OpenRemoteNative.showWindow();
    if (arguments case {'appId': final String id, 'name': final String name}
        when method == 'launchApp' && mounted) {
      _launcher.request(QuickLaunchApp(id, name));
    }
    if (method == 'ctl') return _answerControl(arguments);
    if (method == 'terminal.refresh' || method == 'terminal.terminate') {
      return _terminalCommand?.call(method, arguments);
    }
    return null;
  }

  Future<void> _broadcastTerminalRefresh() async {
    final child = ProcessSessionWindows.child;
    if (child != null) {
      try {
        await child.invoke('terminal.refresh');
      } catch (_) {}
      return;
    }
    final device = widget.arguments['device'];
    final mainId = _mainWindowId;
    if (mainId != null && mainId.isNotEmpty && device is String) {
      try {
        await WindowController.fromWindowId(
          mainId,
        ).invokeMethod<void>('terminal.refresh', {'device': device});
      } catch (_) {}
    }
    try {
      final selfId = (await WindowController.fromCurrentEngine()).windowId;
      for (final w in await WindowController.getAll()) {
        if (w.windowId == selfId || w.arguments.isEmpty) continue;
        final Object? other;
        try {
          other = jsonDecode(w.arguments);
        } on FormatException {
          continue;
        }
        if (other is Map<String, dynamic> &&
            other['type'] == 'terminal' &&
            other['device'] == device) {
          try {
            await w.invokeMethod<void>('terminal.refresh');
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<bool> _terminateLocalTerminal(String id) async {
    final child = ProcessSessionWindows.child;
    if (child != null) {
      try {
        return (await child.invoke('terminal.terminate', {'terminalId': id})) ==
            true;
      } catch (_) {
        return false;
      }
    }
    final key = ProcessSessionWindows.terminalKey({
      ...widget.arguments,
      'terminalId': id,
      'history': false,
    });
    try {
      for (final w in await WindowController.getAll()) {
        if (w.arguments.isEmpty) continue;
        final Object? other;
        try {
          other = jsonDecode(w.arguments);
        } on FormatException {
          continue;
        }
        if (other is Map<String, dynamic> &&
            other['type'] == 'terminal' &&
            ProcessSessionWindows.terminalKey(other) == key) {
          return (await w.invokeMethod<bool>('terminal.terminate', id)) == true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> _connectViewportClient() async {
    final client = _viewportClient;
    if (client == null || !mounted) return;
    await client.connect();
    if (!mounted || client.attached) return;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    if (!mounted || client.attached) return;
    await client.connect();
  }

  Future<void> _show() async {
    final child = ProcessSessionWindows.child;
    if (child == null) {
      try {
        final self = await WindowController.fromCurrentEngine();
        if (mounted && _selfWindowId != self.windowId) {
          setState(() => _selfWindowId = self.windowId);
        }
        await self.setWindowMethodHandler(
          (call) => _handleWindowMethod(call.method, call.arguments),
        );
      } catch (_) {}
    }
    if (_isViewport) {
      unawaited(_connectViewportClient());
    }
    final barHeight = _isTerminal
        ? 36.0
        : _isFiles || _isNotifications
        ? 48.0
        : 46.0;
    final isSession = !_isFiles && !_isNotifications && !_isTerminal;
    final info = await OpenRemoteNative.info();
    final dark = _mode == ThemeMode.dark ||
        (_mode == ThemeMode.system &&
            WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                Brightness.dark);
    final backdrop = isSession
        ? await OpenRemoteNative.enableBackdrop(dark: dark, barHeight: barHeight)
        : ORNativeBackdrop.none;
    final immersive = await OpenRemoteNative.hideTitleBar(
      barHeight: barHeight,
      immersiveFullScreen: isSession,
    );
    ORWindowChrome.customTitleBar = immersive;
    ORWindowChrome.captionButtons =
        immersive && (defaultTargetPlatform == TargetPlatform.windows || defaultTargetPlatform == TargetPlatform.linux);
    ORWindowChrome.startDrag = OpenRemoteNative.startWindowDrag;
    ORWindowChrome.toggleMaximize = OpenRemoteNative.toggleMaximizeWindow;
    ORWindowChrome.minimize = OpenRemoteNative.minimizeWindow;
    ORWindowChrome.close = OpenRemoteNative.closeWindow;
    ORWindowChrome.linuxButtons = immersive && defaultTargetPlatform == TargetPlatform.linux
        ? OpenRemoteNative.buttonLayout : null;
    ORWindowChrome.startResizeTop = ORWindowChrome.linuxButtons == null
        ? OpenRemoteNative.startResizeTop : null;
    ORWindowChrome.maximized = OpenRemoteNative.maximized;
    if (mounted) {
      setState(() {
        _immersive = immersive;
        if (info.os != 'other') {
          _nativeProfile = ORPlatformProfile.forOS(
            info.os,
            info.major,
          ).withNativeBackdrop(backdrop != ORNativeBackdrop.none);
        }
      });
    }
    await OpenRemoteNative.configureWindow(
      title: _isViewport
          ? (widget.arguments['title'] as String? ?? _name)
          : _isTerminal
          ? (widget.arguments['terminalName'] as String? ?? S.ofSystem.termRemote)
          : _isNotifications
          ? S.ofSystem.messageCenter
          : _isFiles
          ? '${S.ofSystem.fileTransfer} · $_name'
          : '$_name - ${S.ofSystem.appName}',
      width: _isViewport
          ? ((widget.arguments['width'] as num?)?.toDouble() ?? 880)
          : _isTerminal
          ? (_terminalList ? 680 : 800)
          : _isNotifications
          ? 720
          : _isFiles
          ? 1040
          : 1280,
      height: _isViewport
          ? ((widget.arguments['height'] as num?)?.toDouble() ?? 560)
          : _isTerminal
          ? (_terminalList ? 480 : 520)
          : _isNotifications
          ? 760
          : _isFiles
          ? 680
          : 800,
      minWidth: _isViewport
          ? 360
          : _isTerminal
          ? (_terminalList ? 400 : 360)
          : _isNotifications
          ? 520
          : _isFiles
          ? 860
          : 500,
      minHeight: _isViewport
          ? 220
          : _isTerminal
          ? (_terminalList ? 260 : 220)
          : _isNotifications
          ? 520
          : _isFiles
          ? 540
          : 500,
    );
    if (child != null) {
      await OpenRemoteNative.showWindow();
      child.ready(_handleWindowMethod);
    } else {
      try {
        await (await WindowController.fromCurrentEngine()).show();
      } catch (_) {}
    }
    if (_isNotifications) {
      final latest = await _sendMainAction('notifications.sync');
      _applyNotifications(latest);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.arguments;
    return ORPlatformScope(
      profile: _nativeProfile ?? ORPlatformProfile.detect(),
      child: MaterialApp(
        navigatorKey: _navigator,
        title: _isNotifications ? S.ofSystem.messageCenter : _name,
        debugShowCheckedModeBanner: false,
        theme: ORTheme.build(brightness: Brightness.light, accent: _accent),
        darkTheme: ORTheme.build(brightness: Brightness.dark, accent: _accent),
        themeMode: _mode,
        locale: _lang == 'system' ? null : Locale(_lang),
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) {
          Widget content = desktopSurface(ORTextEditingShortcuts(child: child!));
          if (_blurController case final blur?) {
            content = ORNativeBlurScope(controller: blur, child: content);
          }
          return content;
        },
        home: Builder(
        builder: (context) {
          _syncNativeDark(Theme.of(context).brightness);
          if (_isNotifications) {
            return MessageCenterView(
              items: _notifications,
              readIds: _readNotificationIds,
              loggedIn: _notificationsLoggedIn,
              standaloneWindow: true,
              leadingInset:
                  _immersive && defaultTargetPlatform == TargetPlatform.macOS
                  ? 72
                  : 0,
              trailing: _immersive && ORWindowChrome.captionButtons
                  ? const ORWindowCaptionButtons(size: 30, maximize: true)
                  : null,
              onMarkRead: _markNotificationRead,
              onMarkAllRead: _markAllNotificationsRead,
            );
          }
          if (_isTerminal && _target != null) {
            return TerminalPage(
              target: _target,
              deviceName: _name,
              desktop: true,
              leadingInset: _immersive && defaultTargetPlatform == TargetPlatform.macOS ? 72 : 0,
              sessionId: widget.arguments['terminalId'] as String?,
              sessionName: widget.arguments['terminalName'] as String?,
              history: widget.arguments['history'] == true,
              bindWindow: (handler) => _terminalCommand = handler,
              onSessionsChanged: _broadcastTerminalRefresh,
              terminateWindow: !_terminalList ? null : _terminateLocalTerminal,
              openWindow: !_terminalList ? null : (item, history) async {
                final session = {
                  'terminalId': item.id,
                  'terminalName': item.name,
                  'history': history,
                };
                final child = ProcessSessionWindows.child;
                if (child != null) {
                  final pid = await child.invoke('terminal.open', session);
                  if (pid is int && pid > 0) {
                    await OpenRemoteNative.allowSessionForeground(pid);
                    await child.invoke('terminal.focus', session);
                  }
                } else {
                  await _openTerminalWindow({...widget.arguments, ...session});
                }
              },
            );
          }
          if (_isFiles) {
            final files = _files;
            return files == null
                ? Scaffold(body: Center(child: Text(S.of(context).remoteFailed)))
                : FileTransferPage(
                    service: files,
                    deviceName: _name,
                    leadingInset:
                        _immersive && defaultTargetPlatform == TargetPlatform.macOS
                        ? 72
                        : 0,
                    trailing: _immersive && ORWindowChrome.captionButtons
                        ? const ORWindowCaptionButtons(size: 30, maximize: true)
                        : null,
                  );
          }
          if (_isViewport && _viewportClient != null) {
            return Scaffold(
              backgroundColor: _hasNativeBackdrop ? Colors.transparent : null,
              body: SessionViewportPage(
                key: _viewportPageKey,
                client: _viewportClient!,
                leadingInset:
                    _immersive && defaultTargetPlatform == TargetPlatform.macOS
                    ? 64
                    : 0,
                trailing: _immersive && ORWindowChrome.captionButtons
                    ? const ORWindowCaptionButtons(size: 32, maximize: true)
                    : null,
              ),
            );
          }
          return Scaffold(
            backgroundColor: _hasNativeBackdrop ? Colors.transparent : null,
            body: SessionUpdateGate(
              target: _target,
              onExit: OpenRemoteNative.closeWindow,
              builder: (_, connection) => SessionPreviewPage(
                connection: connection,
                deviceName: _name,
                seed: (a['seed'] as num?)?.toInt() ?? 0,
                wallpaper: _wallpaper,
                onExit: OpenRemoteNative.closeWindow,
                menuOpen: false,
                connecting: true,
                remote: _target,
                preferenceHost: _preferenceHost,
                launcher: _launcher,
                mainWindowId: _selfWindowId,
                bindIpcHandler: (handler) => _sessionIpcHandler = handler,
                onFiles: supportsFileTarget(_target)
                    ? (target, relayOnly) => openFileTransfer(
                        context,
                        target: target,
                        relayOnly: relayOnly,
                        deviceName: _name,
                        appearance: {
                          'mode': _mode.name,
                          'accent': _accent.name,
                          'lang': _lang,
                        },
                      )
                    : null,
                leadingInset:
                    _immersive && defaultTargetPlatform == TargetPlatform.macOS
                    ? 64
                    : 0,
                trailing: _immersive && ORWindowChrome.captionButtons
                    ? const ORWindowCaptionButtons(size: 32, maximize: true)
                    : null,
              ),
            ),
          );
        },
      ),
      ),
    );
  }
}
