// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show kReleaseMode, kIsWeb, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'logging/app_logger.dart';

import 'appearance_preferences.dart';
import 'chrome.dart';
import 'ctl/ctl_server.dart';
import 'debug_env.dart';
import 'device_update_ui.dart';
import 'dialogs.dart';
import 'host_name.dart';
import 'incoming.dart';
import 'macos_app.dart';
import 'mobile_orientation.dart';
import 'ui_refresh.dart';
import 'utility_windows.dart';
import 'pages/session/detached_toolbar.dart';
import 'pages/session/mobile_video.dart';
import 'pages/second_display_receiver.dart';
import 'pages/settings.dart';
import 'pages/windows_general_settings.dart';
import 'process_session_window.dart';
import 'session_window.dart';
import 'shell.dart';
import 'second_display.dart';
import 'lan_ui.dart';
import 'state.dart';
import 'strings.dart';

@pragma('vm:entry-point')
void detachedToolbarMain() {
  WidgetsFlutterBinding.ensureInitialized();
  AppLogger.start(secondaryWindow: true);
  runApp(const DetachedToolbarApp());
}

Future<void> main(List<String> args) async {
  // A remote session window (own engine) or the main window.
  WidgetsFlutterBinding.ensureInitialized();
  final child = ProcessSessionWindows.supported &&
      args.firstOrNull == ProcessSessionWindows.launchArgument;
  AppLogger.start(secondaryWindow: child);
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  if (child) {
    unawaited(_startProcessSession(args));
    return;
  }
  final session = sessionWindowArguments(args);
  OpenRemoteNative.installEditShortcuts();
  if (debugEvents) _logShortcutKeys();
  if (session == null) {
    await resolveLocalDeviceName();
  }
  Widget app = session != null
      ? SessionWindowApp(arguments: session)
      : OpenRemoteApp(initialAppearance: await loadAppearance());
  // Include the root navigator (login, messages and sessions), not just AppShell.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
    final info = await OpenRemoteNative.info();
    if (info.supportsGlassBarButtons) {
      app = ORGlassBarScope(child: app);
    }
  }
  if (session == null && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    UiRefresh.instance.install();
  }
  runApp(app);
}

Future<void> _startProcessSession(List<String> args) async {
  try {
    final child = await ProcessSessionChild.connect(
      args, () => unawaited(OpenRemoteNative.closeWindow()),
    );
    final arguments = await child.arguments;
    ProcessSessionWindows.child = child;
    OpenRemoteNative.installEditShortcuts();
    runApp(SessionWindowApp(arguments: arguments));
  } catch (_) {
    await OpenRemoteNative.closeWindow();
  }
}

/// OPENREMOTE_DEBUG_EVENTS=1 prints pointer events (diagnosing desktop input).
final bool debugEvents = debugEventsFromEnvironment();

void logDebugEvent(String line) => appendDebugLog(line);

/// Debug builds: logs ⌘-key presses Flutter receives, the focused node and
/// what the clipboard returns, plus the same keys as AppKit sees them.
void _logShortcutKeys() {
  WidgetsFlutterBinding.ensureInitialized();
  logDebugEvent('--- start');
  OpenRemoteNative.enableKeyLog();
  final server = Uri.tryParse(AppState.defaultServer);
  probeConnections([
    ('127.0.0.1', server?.port ?? 8080),
    if (server != null && server.host.isNotEmpty) (server.host, server.port),
  ]);
  HardwareKeyboard.instance.addHandler((event) {
    if (event is KeyDownEvent && HardwareKeyboard.instance.isMetaPressed) {
      logDebugEvent('flutter key ⌘${event.logicalKey.keyLabel} focus=${FocusManager.instance.primaryFocus}');
      if (event.logicalKey == LogicalKeyboardKey.keyV) {
        Clipboard.getData(Clipboard.kTextPlain).then(
          (d) => logDebugEvent('clipboard text=${d?.text == null ? 'null' : '${d!.text!.length} chars'}'),
          onError: (Object e) => logDebugEvent('clipboard error $e'),
        );
      }
    }
    return false;
  });
}

class OpenRemoteApp extends StatefulWidget {
  const OpenRemoteApp({super.key, this.client, this.initialAppearance});

  /// The main window owns this notifier and disposes it on shutdown.
  final ORAppearance? initialAppearance;

  /// Server client; tests pass one backed by a fake HTTP client.
  final OpenRemoteClient? client;

  @override
  State<OpenRemoteApp> createState() => _OpenRemoteAppState();
}

class _OpenRemoteAppState extends State<OpenRemoteApp> {
  late final appearance = widget.initialAppearance ?? ORAppearance(locale: const Locale('zh'));
  late final state = AppState(appearance: appearance, client: widget.client)..restore();
  late final ORNativeBlurController? _androidBlurController =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android
          ? ORNativeBlurController(
              onPanels: (panels) {
                unawaited(
                  OpenRemoteNative.setBlurPanels([
                    for (final p in panels) p.toMap(),
                  ]),
                );
              },
            )
          : null;
  // Open session windows follow appearance changes made here.
  VoidCallback? _stopAppearanceSync;
  VoidCallback? _stopUtilitySync;
  StreamSubscription<String>? _trayActions;
  String? _menuLanguage;
  bool _menuHasRequest = false;
  // `open-remote ctl`.
  Future<void Function()?>? _ctlServer;
  AppLifecycleListener? _displayLifecycle;
  MaterialPageRoute<void>? _displayRoute;
  bool _initialOrientationApplied = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // UIKit keeps this preference across backgrounding. Only set it once so
    // dependency changes during a desktop session cannot override its axis.
    if (!_initialOrientationApplied &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS) {
      _initialOrientationApplied = true;
      if (locksPortraitOutsideSession(View.of(context).display)) {
        unawaited(
          SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]),
        );
      }
    }
  }

  @override
  void initState() {
    super.initState();
    if (state.supportsLan) installLanDialogs(state);
    if (kReleaseMode && !AppState.demoMode) {
      state.updates.start();
    }
    state.reportDeviceToolError = (error) {
      final context = rootNavigatorKey.currentContext;
      if (context == null) return;
      final message = error.isEmpty
          ? S.of(context).deviceToolFailed
          : S.of(context).said(error);
      showOUToast(context, message);
    };
    _stopAppearanceSync = syncSessionAppearance(appearance);
    _stopUtilitySync = syncUtilityWindows(state);
    if (MacApp.supported) {
      MacApp.setAppHandlers(
        onQuit: () async {
          await _stopCtlServer();
          await state.prepareToQuit();
        },
        onOpenSettings: _openInlineSettings,
        onOpenAbout: _openInlineAbout,
      );
      state.addListener(_syncMacRequest);
    }
    if (CloseToTray.supported) {
      _trayActions = OpenRemoteNative.trayActions.listen((action) {
        if (action == 'openSettings') {
          _openInlineSettings();
        } else if (action == 'openAbout') {
          _openInlineAbout();
        } else if (action == 'hidden') {
          final context = rootNavigatorKey.currentContext;
          if (context != null && context.mounted) unawaited(CloseToTray.hint(S.of(context)));
        }
      });
    }
    if (MacApp.supported || WinApp.supported || (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux)) {
      appearance.addListener(_syncDesktopLanguage);
      _syncDesktopLanguage();
    }
    _ctlServer = startCtlServer(CtlService(state));
    if (SecondDisplay.canReceive) {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      state.secondDisplay.setForeground(lifecycle == null || lifecycle == AppLifecycleState.resumed);
      _displayLifecycle = AppLifecycleListener(
        onResume: () => state.secondDisplay.setForeground(true),
        onHide: () => state.secondDisplay.setForeground(false),
        onPause: () => state.secondDisplay.setForeground(false),
        onDetach: () => state.secondDisplay.setForeground(false),
      );
      state.secondDisplay.addListener(_syncSecondDisplayRoute);
    }
  }

  void _syncSecondDisplayRoute() {
    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) return;
    final display = state.secondDisplay;
    final existing = _displayRoute;
    if (display.invite == null) {
      _displayRoute = null;
      if (existing != null && existing.isActive) navigator.removeRoute(existing);
      return;
    }
    if (existing != null) return;
    final route = MaterialPageRoute<void>(builder: (_) => SecondDisplayReceiverPage(display));
    _displayRoute = route;
    unawaited(navigator.push(route).whenComplete(() {
      if (_displayRoute == route) {
        _displayRoute = null;
        display.stopReceiving();
      }
    }));
  }

  void _openInlineSettings() {
    final context = rootNavigatorKey.currentContext;
    if (context == null) return;
    if (MacApp.supported) {
      unawaited(MacApp.showMainWindow());
    } else if (WinApp.supported) {
      unawaited(OpenRemoteNative.showWindow());
    }
    unawaited(showSettingsDialog(context));
  }

  void _openInlineAbout() {
    final context = rootNavigatorKey.currentContext;
    if (context == null) return;
    if (MacApp.supported) {
      unawaited(MacApp.showMainWindow());
    } else if (WinApp.supported) {
      unawaited(OpenRemoteNative.showWindow());
    }
    unawaited(showAboutOUDialog(context));
  }

  Future<void> _stopCtlServer() async {
    final server = _ctlServer;
    _ctlServer = null;
    (await server)?.call();
  }

  void _syncDesktopLanguage() {
    final locale = appearance.locale ??
        WidgetsBinding.instance.platformDispatcher.locale;
    final language = locale.languageCode == 'en' ? 'en' : 'zh';
    if (_menuLanguage == language) return;
    _menuLanguage = language;
    if (MacApp.supported) {
      unawaited(MacApp.setLanguage(language));
    } else if (WinApp.supported || (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux)) {
      final title = language == 'en' ? 'Open Remote' : '开源远控';
      unawaited(OpenRemoteNative.setLanguage(language));
      unawaited(OpenRemoteNative.setWindowTitle(title));
    }
  }

  void _syncMacRequest() {
    final pending = state.pendingRequest != null;
    if (_menuHasRequest == pending) return;
    _menuHasRequest = pending;
    unawaited(MacApp.setIncomingRequest(pending));
  }

  @override
  void dispose() {
    unawaited(_stopCtlServer());
    _stopAppearanceSync?.call();
    _stopUtilitySync?.call();
    unawaited(_trayActions?.cancel());
    if (MacApp.supported) {
      MacApp.setAppHandlers();
      state.removeListener(_syncMacRequest);
    }
    if (MacApp.supported || WinApp.supported || (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux)) {
      appearance.removeListener(_syncDesktopLanguage);
    }
    _displayLifecycle?.dispose();
    if (_displayLifecycle != null) state.secondDisplay.removeListener(_syncSecondDisplayRoute);
    _androidBlurController?.dispose();
    state.dispose();
    appearance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appearance,
      builder: (context, _) => MaterialApp(
        onGenerateTitle: (context) => S.of(context).appName,
        navigatorKey: rootNavigatorKey,
        debugShowCheckedModeBanner: false,
        themeMode: appearance.themeMode,
        theme: ORTheme.build(brightness: Brightness.light, accent: appearance.accent),
        darkTheme: ORTheme.build(brightness: Brightness.dark, accent: appearance.accent),
        themeAnimationDuration: ORMotion.slow,
        locale: appearance.locale,
        supportedLocales: const [Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) {
          if (!kIsWeb && (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
            final theme = Theme.of(context);
            final dark = theme.brightness == Brightness.dark;
            child = AnnotatedRegion<SystemUiOverlayStyle>(
              value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Colors.transparent,
                systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
                systemStatusBarContrastEnforced: false,
                systemNavigationBarContrastEnforced: false,
              ),
              child: ValueListenableBuilder<bool>(
                valueListenable: MobileVideo.underlayHole,
                builder: (_, hole, inner) => ColoredBox(
                  color: hole ? Colors.transparent : theme.scaffoldBackgroundColor,
                  child: inner,
                ),
                child: child,
              ),
            );
          }
          final mac = defaultTargetPlatform == TargetPlatform.macOS;
          final body = ORTextEditingShortcuts(
            child: debugEvents
                ? Listener(
                    onPointerDown: (e) => logDebugEvent('down ${e.position} kind=${e.kind} buttons=${e.buttons}'),
                    onPointerUp: (e) => logDebugEvent('up ${e.position}'),
                    child: child,
                  )
                : child!,
          );
          Widget root = AppScope(
            state: state,
            child: IncomingRequestListener(
              state: state,
              child: LocalUpdateNotice(
                state: state,
                child: CallbackShortcuts(
                  bindings: {
                    for (final useMeta
                        in ORMetrics.of(context).isMobileLayout ? [true, false] : [mac])
                      SingleActivator(
                        LogicalKeyboardKey.comma,
                        meta: useMeta,
                        control: !useMeta,
                      ): () {
                        final navContext = rootNavigatorKey.currentContext;
                        if (navContext == null) return;
                        if (ORMetrics.of(navContext).isMobileLayout) {
                          unawaited(openMobileSettings(navContext, appearance));
                          return;
                        }
                        unawaited(showSettingsDialog(navContext));
                      },
                  },
                  child: desktopSurface(body),
                ),
              ),
            ),
          );
          if (_androidBlurController case final blur?) {
            root = ORNativeBlurScope(controller: blur, child: root);
          }
          return root;
        },
        home: const AppShell(),
      ),
    );
  }
}
