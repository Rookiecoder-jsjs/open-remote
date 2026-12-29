// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum MacCloseAction { hide, quit }

enum MacWakeMode { system, pluggedIn, always }

enum MacLoginStatus {
  disabled,
  enabled,
  requiresApproval,
  unsupported,
  unavailable,
}

enum MacAWDLHelper { missing, ready, update, inactive }

class MacAppPreferences {
  const MacAppPreferences({
    required this.closeAction,
    required this.wakeMode,
    required this.loginStatus,
    this.pauseAWDL = true,
    this.awdlExplained = false,
    this.awdlHelper = MacAWDLHelper.missing,
  });

  final MacCloseAction closeAction;
  final MacWakeMode wakeMode;
  final MacLoginStatus loginStatus;

  final bool pauseAWDL;
  final bool awdlExplained;
  final MacAWDLHelper awdlHelper;
}

abstract final class MacApp {
  static const _channel = MethodChannel('openremote/macos_app');

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  static Future<MacAppPreferences> preferences() => _preferences('preferences');

  static Future<MacAppPreferences> setCloseAction(MacCloseAction action) =>
      _preferences('setCloseAction', action.name);

  static Future<MacAppPreferences> setWakeMode(MacWakeMode mode) =>
      _preferences('setWakeMode', mode.name);

  static Future<MacAppPreferences> setLaunchAtLogin(bool enabled) async {
    var state = await _preferences('setLaunchAtLogin', enabled);
    // The system can publish the new login item asynchronously. Only read
    // back its status here. Never repeat the user's registration request.
    bool matches(MacLoginStatus status) => enabled
        ? status == MacLoginStatus.enabled ||
              status == MacLoginStatus.requiresApproval
        : status == MacLoginStatus.disabled ||
              status == MacLoginStatus.unavailable;
    for (final ms in [100, 300, 600]) {
      if (matches(state.loginStatus)) return state;
      await Future<void>.delayed(Duration(milliseconds: ms));
      state = await preferences();
    }
    if (!matches(state.loginStatus)) {
      throw PlatformException(code: 'login_item_not_confirmed');
    }
    return state;
  }

  static Future<MacAppPreferences> openLoginItems() =>
      _preferences('openLoginItems');

  static Future<MacAppPreferences> setPauseAWDL(bool enabled, String prompt) =>
      _preferences('setPauseAWDL', {'enabled': enabled, 'prompt': prompt});

  static Future<MacAppPreferences> removeAWDLHelper(String prompt) =>
      _preferences('removeAWDLHelper', {'prompt': prompt});

  static Future<MacAppPreferences> _preferences(
    String method, [
    Object? arguments,
  ]) async {
    final values = await _channel.invokeMapMethod<String, Object?>(
      method,
      arguments,
    );
    if (values == null) {
      throw const FormatException('Missing macOS preferences');
    }
    return MacAppPreferences(
      closeAction: MacCloseAction.values.byName(
        values['closeAction'] as String,
      ),
      wakeMode: MacWakeMode.values.byName(values['wakeMode'] as String),
      loginStatus: MacLoginStatus.values.byName(
        values['loginStatus'] as String,
      ),
      pauseAWDL: values['pauseAWDL'] != false,
      awdlExplained: values['awdlExplained'] == true,
      awdlHelper:
          MacAWDLHelper.values.asNameMap()[values['awdlHelper']] ??
          MacAWDLHelper.missing,
    );
  }

  static void setAppHandlers({
    Future<void> Function()? onQuit,
    VoidCallback? onOpenSettings,
    VoidCallback? onOpenAbout,
  }) {
    if (!supported) return;
    if (onQuit == null && onOpenSettings == null && onOpenAbout == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'prepareToQuit':
          if (onQuit != null) await onQuit();
        case 'openSettings':
          onOpenSettings?.call();
        case 'openAbout':
          onOpenAbout?.call();
        default:
          throw MissingPluginException();
      }
    });
  }

  static Future<void> setLanguage(String language) =>
      _notify('setLanguage', language);

  static Future<void> setIncomingRequest(bool pending) =>
      _notify('setIncomingRequest', pending);

  static Future<void> showIncomingRequest() => _notify('showIncomingRequest');

  static Future<void> showMainWindow() => _notify('showMainWindow');

  static Future<void> _notify(String method, [Object? argument]) async {
    try {
      await _channel.invokeMethod<void>(method, argument);
    } on MissingPluginException {
      // Widget tests and runners with no macOS application channel.
    }
  }
}
