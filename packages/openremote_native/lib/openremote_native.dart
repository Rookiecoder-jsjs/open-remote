// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

/// Thin bridge to the host OS for things Flutter cannot draw itself:
///
/// * the window backdrop behind a transparent Flutter view — Liquid Glass on
///   macOS 26, sidebar vibrancy on macOS 15, Mica on Windows 11;
/// * the system tab bar on iOS 26 (Liquid Glass).
///
/// Every call is safe on any platform: unsupported hosts report `false` /
/// [ORNativeBackdrop.none] and callers keep their Flutter-drawn fallback.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

export 'src/keyboard_hook.dart';
export 'src/pointer_lock.dart';
export 'src/remote.dart';

/// What the host drew behind the Flutter view.
enum ORNativeBackdrop {
  /// Nothing; Flutter paints every pixel.
  none,

  /// macOS 26 `NSGlassEffectView`.
  liquidGlass,

  /// macOS 15 `NSVisualEffectView` (sidebar material).
  vibrancy,

  /// Windows 11 Mica (`DWMSBT_MAINWINDOW`).
  mica,
}

/// OS facts reported by the native side.
@immutable
class ORNativeInfo {
  const ORNativeInfo({
    required this.os,
    required this.major,
    required this.minor,
    required this.build,
    this.glassBarButtons = false,
  });

  /// `macos`, `ios`, `windows`, or `other`.
  final String os;
  final int major;
  final int minor;

  /// Windows build number (22621 …); 0 elsewhere.
  final int build;
  final bool glassBarButtons;

  static const unknown = ORNativeInfo(os: 'other', major: 0, minor: 0, build: 0);

  bool get isMacOS26 => os == 'macos' && major >= 26;
  bool get supportsGlassBarButtons => isIOS26 && glassBarButtons;
  bool get isIOS26 => os == 'ios' && major >= 26;

  /// Mica needs Windows 11 22H2 (build 22621) for the system backdrop API.
  bool get supportsMica => os == 'windows' && build >= 22621;

  @override
  String toString() => '$os $major.$minor ($build)';
}

/// External files dragged from Finder / Windows Explorer into this window.
@immutable
class ExternalFileDropEvent {
  const ExternalFileDropEvent({
    required this.phase,
    required this.x,
    required this.y,
    this.paths = const [],
  });

  /// `entered`, `updated`, `exited`, or `dropped`.
  final String phase;
  final double x;
  final double y;
  final List<String> paths;
}

abstract final class OpenRemoteNative {
  static const _channel = MethodChannel('openremote_native');

  static bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  /// OS name and version. Returns [ORNativeInfo.unknown] when the plugin is
  /// not available (web, tests).
  static Future<ORNativeInfo> info() async {
    if (!_supported) return ORNativeInfo.unknown;
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('info');
      if (m == null) return ORNativeInfo.unknown;
      return ORNativeInfo(
        os: m['os'] as String? ?? 'other',
        major: m['major'] as int? ?? 0,
        minor: m['minor'] as int? ?? 0,
        build: m['build'] as int? ?? 0,
        glassBarButtons: m['glassBarButtons'] == true,
      );
    } on MissingPluginException {
      return ORNativeInfo.unknown;
    } on PlatformException {
      return ORNativeInfo.unknown;
    }
  }

  /// Hardware and OS fields available on this installation.
  static Future<Map<String, Object?>?> deviceDetails() async {
    if (!_supported) return null;
    try {
      return await _channel.invokeMapMethod<String, Object?>('deviceDetails');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// User-visible OS computer name (unaffected by DHCP / router hostnames).
  /// Mobile devices report their model instead of a network hostname.
  static Future<String?> computerName() async {
    if (!_supported) return null;
    try {
      final name = await _channel.invokeMethod<String>('computerName');
      final trimmed = name?.trim() ?? '';
      return trimmed.isEmpty ? null : trimmed;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Puts the best available material behind the window and makes the
  /// Flutter view transparent. Afterwards, any pixel Flutter leaves
  /// transparent shows the material — so only paint chrome (sidebar, title
  /// bar) transparently and keep content opaque.
  ///
  /// Desktop only (macOS, Windows). Returns what was applied.
  static Future<ORNativeBackdrop> enableBackdrop({required bool dark, double barHeight = 0}) async {
    if (!_desktop) {
      return ORNativeBackdrop.none;
    }
    try {
      final name = await _channel.invokeMethod<String>('enableBackdrop', {
        'dark': dark,
        if (barHeight > 0) 'barHeight': barHeight,
      });
      return ORNativeBackdrop.values.firstWhere((b) => b.name == name, orElse: () => ORNativeBackdrop.none);
    } on MissingPluginException {
      return ORNativeBackdrop.none;
    } on PlatformException {
      return ORNativeBackdrop.none;
    }
  }

  /// Whether the host supports OS-native behind-overlay blur panels over a
  /// hardware video view (macOS NSVisualEffectView, Android 12+ SurfaceFlinger).
  static Future<bool> supportsNativeBlur() async {
    if (kIsWeb) return false;
    if (defaultTargetPlatform == TargetPlatform.macOS) return true;
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('supportsNativeBlur') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Updates the host's native blur backdrop panels (macOS `NSVisualEffectView`
  /// or Android 12+ SurfaceFlinger blur window positioned between the native
  /// video surface and Flutter's overlay layer).
  /// Pass an empty list to clear all blur panels. No-op on other platforms.
  static Future<void> setBlurPanels(List<Map<String, double>> panels) async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.macOS &&
            defaultTargetPlatform != TargetPlatform.android)) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('setBlurPanels', panels);
    } on MissingPluginException {
      // Older plugin or test harness without the handler.
    } on PlatformException {
      // Window may have detached mid-frame.
    }
  }

  /// Applies a remote host's cursor PNG directly to the local OS hardware cursor
  /// (macOS NSCursor, Windows HCURSOR via WM_SETCURSOR, Linux GdkCursor).
  static Future<void> setRemoteCursor({
    required Uint8List bytes,
    double logicalWidth = 0,
    double logicalHeight = 0,
    double hotX = 0,
    double hotY = 0,
  }) =>
      _call<void>('setRemoteCursor', {
        'bytes': bytes,
        'logicalWidth': logicalWidth,
        'logicalHeight': logicalHeight,
        'hotX': hotX,
        'hotY': hotY,
      });

  /// Restores the default OS cursor after leaving the remote video viewport.
  static Future<void> resetRemoteCursor() => _call<void>('resetRemoteCursor');

  static bool get _desktop =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.windows || defaultTargetPlatform == TargetPlatform.linux);

  static Future<T?> _call<T>(String method, [Object? args]) async {
    if (!_desktop) return null;
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Starts moving the window with the current mouse-down (once Flutter
  /// draws the title bar: macOS backdrop, Windows immersive title bar).
  static Future<void> startWindowDrag() => _call<void>('startDrag');

  /// Windows: starts resizing from the top edge (the hidden caption took the
  /// native top border).
  static Future<void> startResizeTop() async {
    if (defaultTargetPlatform == TargetPlatform.windows) await _call<void>('startResizeTop');
  }

  static Future<void> minimizeWindow() => _call<void>('minimize');
  static Future<void> toggleMaximizeWindow() => _call<void>('toggleMaximize');
  static Future<void> closeWindow() => _call<void>('close');
  static Future<void> showWindow() => _call<void>('showWindow');
  static Future<void> allowSessionForeground(int pid) =>
      _call<void>('allowSessionForeground', pid);

  /// macOS: binds a child helper PID (terminal-client, files-client) to the
  /// owning window so native willClose/engine teardown reaps it synchronously.
  static Future<void> registerHelperPid(int pid) async {
    if (defaultTargetPlatform == TargetPlatform.macOS && pid > 0) {
      await _call<void>('registerHelperPid', pid);
    }
  }

  static Future<void> unregisterHelperPid(int pid) async {
    if (defaultTargetPlatform == TargetPlatform.macOS && pid > 0) {
      await _call<void>('unregisterHelperPid', pid);
    }
  }

  /// macOS: enters or leaves full screen. [fullScreen] follows it once
  /// [watchFullScreen] was called.
  static Future<int> monitorCount() async => await _call<int>('monitorCount') ?? 1;

  static Future<void> toggleFullScreen() => _call<void>('toggleFullScreen');

  /// Android: asks for the display mode with the highest refresh rate ≤ [hz]
  /// at the current resolution (0: back to the system's choice). Returns the
  /// rate asked for (0 when none / not supported).
  static Future<double> preferRefreshRate(int hz) async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return 0;
    }
    try {
      return await _channel.invokeMethod<double>('preferRefreshRate', {'hz': hz}) ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }

  /// Mobile: the highest refresh rate this display offers at its current
  /// resolution (0 when unknown).
  static Future<double> maxRefreshRate() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return 0;
    }
    try {
      return await _channel.invokeMethod<double>('maxRefreshRate') ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }

  /// iOS: latest single-side physical display cutout insets (Dynamic Island /
  /// notch only; never symmetric opposite-side padding or bottom home bar).
  static final ValueNotifier<EdgeInsets?> displayCutout = ValueNotifier(null);

  static EdgeInsets? _parseEdgeInsets(Object? raw) {
    if (raw is! Map) return null;
    double read(String k) {
      final v = (raw[k] as num?)?.toDouble() ?? 0;
      return v.isFinite && v > 0 ? v : 0;
    }
    return EdgeInsets.fromLTRB(
      read('left'),
      read('top'),
      read('right'),
      read('bottom'),
    );
  }

  /// iOS: queries the single-side physical cutout insets for the active window
  /// scene and subscribes to orientation-flip updates on [displayCutout].
  /// Returns null on non-iOS platforms or when unavailable.
  static Future<EdgeInsets?> displayCutoutInsets() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return null;
    _listen();
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'displayCutoutInsets',
      );
      final parsed = _parseEdgeInsets(raw);
      if (parsed != null) displayCutout.value = parsed;
      return parsed;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Whether this engine's window is (entering) full screen.
  static final ValueNotifier<bool> fullScreen = ValueNotifier(false);

  /// Starts updating [fullScreen].
  static Future<void> watchFullScreen() async {
    if (!_desktop) return;
    _listen();
    fullScreen.value = await _call<bool>('isFullScreen') ?? false;
  }

  static Future<void> setWindowTitle(String title) =>
      _call<void>('setWindowTitle', title);

  /// Updates the host's localized shell strings (e.g. Windows tray menu/tooltip).
  static Future<void> setLanguage(String language) =>
      _call<void>('setLanguage', language);

  /// Sets this window's title, size (logical pixels, fitted to the screen),
  /// minimum size and centres it. Used by windows the app opens itself,
  /// e.g. a remote session.
  static Future<void> configureWindow({
    required String title,
    required double width,
    required double height,
    double minWidth = 640,
    double minHeight = 400,
    bool resizable = true,
    bool closeOnly = false,
  }) =>
      _call<void>('configureWindow', {
        'title': title,
        'width': width,
        'height': height,
        'minWidth': minWidth,
        'minHeight': minHeight,
        'resizable': resizable,
        'closeOnly': closeOnly,
      });

  /// Whether the window is maximized (zoomed on macOS). Updated by the
  /// Windows host after [enableImmersiveTitleBar].
  static final buttonLayout = ValueNotifier<String>(":minimize,maximize,close");
  static final ValueNotifier<bool> maximized = ValueNotifier(false);

  /// Windows and Linux draw caption buttons in Flutter and keep native resize borders.
  static Future<bool> enableImmersiveTitleBar() async {
    if (kIsWeb || (defaultTargetPlatform != TargetPlatform.windows &&
        defaultTargetPlatform != TargetPlatform.linux)) {
      return false;
    }
    _listen();
    if (defaultTargetPlatform == TargetPlatform.linux) {
      buttonLayout.value = await _call<String>('buttonLayout') ?? buttonLayout.value;
    }
    final ok = await _call<bool>('enableImmersiveTitleBar') ?? false;
    if (ok) maximized.value = await _call<bool>('isMaximized') ?? false;
    return ok;
  }

  /// Locally installed desktop applications and their optional PNG icons.
  static Future<List<Object?>> listInstalledApps() async =>
      await _channel.invokeListMethod<Object?>('listInstalledApps') ?? const [];

  /// This computer's desktop wallpaper as a JPEG of at most 96 KiB (the
  /// size the server accepts), for the device's cover on the account. macOS
  /// (dynamic wallpapers give one frame) and Windows; null elsewhere or
  /// when unavailable.
  static Future<Uint8List?> wallpaper() async {
    if (!_desktop) return null;
    try {
      return await _channel.invokeMethod<Uint8List>('wallpaper');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Cheap fingerprint of the current wallpaper (file and modification
  /// time): poll it and call [wallpaper] only when it changes.
  static Future<String?> wallpaperStamp() => _call<String>('wallpaperStamp');

  static final _windowClosingController = StreamController<void>.broadcast();

  static Stream<void> get windowClosing {
    _listen();
    return _windowClosingController.stream;
  }

  static final _windowCloseRequestedController = StreamController<void>.broadcast();

  /// macOS: fired when the user clicks the native close button on a session
  /// window with an active viewer so Flutter can present its own confirmation.
  static Stream<void> get windowCloseRequested {
    _listen();
    return _windowCloseRequestedController.stream;
  }

  static final _windowDragEndedController = StreamController<void>.broadcast();

  /// macOS: fired when a custom title-bar window drag completes (`leftMouseUp`).
  static Stream<void> get windowDragEnded {
    _listen();
    return _windowDragEndedController.stream;
  }

  static final _trayActionsController = StreamController<String>.broadcast();

  /// Tray menu actions (`openSettings`, `openAbout`), and `hidden` when closing
  /// the main window left the app in the tray.
  static Stream<String> get trayActions {
    _listen();
    return _trayActionsController.stream;
  }

  static bool _listening = false;
  static final StreamController<ExternalFileDropEvent> _dropController =
      StreamController<ExternalFileDropEvent>.broadcast();

  /// External OS file drop events (`entered` / `updated` / `exited` / `dropped`)
  /// for the current window after [enableExternalFileDrop] is enabled.
  static Stream<ExternalFileDropEvent> get externalFileDrops {
    _listen();
    return _dropController.stream;
  }

  /// Resolves the bundled `open-remote` helper executable and sanitized environment.
  static Future<({String path, Map<String, String> environment})?> helperInfo() async {
    if (!_desktop) return null;
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('helperInfo');
      final path = m?['path'] as String?;
      if (path == null || path.isEmpty) return null;
      final rawEnv = m?['environment'];
      final env = <String, String>{};
      if (rawEnv is Map) {
        for (final entry in rawEnv.entries) {
          if (entry.key is String && entry.value is String) {
            env[entry.key as String] = entry.value as String;
          }
        }
      }
      return (path: path, environment: env);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Selects and reveals [path] in Finder (macOS) or Windows Explorer.
  static Future<bool> revealInFileManager(String path) async {
    if (!_desktop || path.isEmpty) return false;
    return await _call<bool>('revealInFileManager', {'path': path}) ?? false;
  }

  /// Shows the system folder picker; returns the chosen path, or null when
  /// the user cancels or the platform has no picker.
  static Future<String?> pickDirectory({String? title, String? initial}) async {
    if (!_desktop) return null;
    return _call<String>('pickDirectory', {'title': ?title, 'initial': ?initial});
  }

  static Future<String?> pickCablePackage() =>
      _call<String>('pickCablePackage', {'title': 'VBCABLE_Driver_Pack46.zip'});

  /// Enables or disables external OS file drag-and-drop for this window.
  static Future<bool> enableExternalFileDrop(bool enabled) async {
    if (!_desktop) return false;
    _listen();
    return await _call<bool>('enableExternalFileDrop', {'enabled': enabled}) ?? false;
  }

  /// Calls from the host: window state (Windows) and edit shortcuts (macOS).
  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'buttonLayout':
          if (call.arguments case final String layout) buttonLayout.value = layout;
        case 'maximized':
          maximized.value = call.arguments == true;
        case 'fullScreen':
          fullScreen.value = call.arguments == true;
        case 'displayCutoutInsetsChanged':
          final parsed = _parseEdgeInsets(call.arguments);
          if (parsed != null) displayCutout.value = parsed;
        case 'editShortcut':
          runEditShortcut(call.arguments as String? ?? '');
        case 'windowClosing':
          _windowClosingController.add(null);
        case 'windowCloseRequested':
          _windowCloseRequestedController.add(null);
        case 'windowDragEnded':
          _windowDragEndedController.add(null);
        case 'trayAction':
          if (call.arguments is String) {
            _trayActionsController.add(call.arguments as String);
          }
        case 'externalFileDrop':
          final args = call.arguments;
          if (args is Map) {
            final phase = args['phase'] as String? ?? '';
            final x = (args['x'] as num?)?.toDouble() ?? 0;
            final y = (args['y'] as num?)?.toDouble() ?? 0;
            final rawPaths = args['paths'];
            final paths = <String>[
              if (rawPaths is List)
                for (final p in rawPaths)
                  if (p is String && p.isNotEmpty) p,
            ];
            if (phase.isNotEmpty) {
              _dropController.add(ExternalFileDropEvent(phase: phase, x: x, y: y, paths: paths));
            }
          }
      }
    });
  }

  /// macOS: lets ⌘V/⌘C/⌘X/⌘A/⌘Z/⇧⌘Z work in text fields. The host takes
  /// these keys while a Flutter text field is focused (they did not reach
  /// Flutter's keyboard pipeline, e.g. with some input methods) and asks
  /// for the edit here. Call once per engine at startup.
  static void installEditShortcuts() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return;
    _listen();
  }

  /// Runs an edit ('paste', 'copy', 'cut', 'selectAll', 'undo', 'redo') on
  /// the focused text field. Returns whether a field took it.
  @visibleForTesting
  static bool runEditShortcut(String action) {
    const cause = SelectionChangedCause.keyboard;
    final Intent? intent = switch (action) {
      'paste' => const PasteTextIntent(cause),
      'copy' => CopySelectionTextIntent.copy,
      'cut' => const CopySelectionTextIntent.cut(cause),
      'selectAll' => const SelectAllTextIntent(cause),
      'undo' => const UndoTextIntent(cause),
      'redo' => const RedoTextIntent(cause),
      _ => null,
    };
    final context = FocusManager.instance.primaryFocus?.context;
    if (intent == null || context == null) return false;
    if (Actions.maybeFind<Intent>(context, intent: intent) == null) return false;
    Actions.invoke(context, intent);
    return true;
  }

  /// Debugging: logs ⌘-key events as AppKit delivers them (and the first
  /// responder) to `<temp>/openremote_events.log`. macOS only; no-op elsewhere.
  static Future<void> enableKeyLog() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _call<void>('enableKeyLog');
    } catch (_) {}
  }

  /// Immersive title bar for windows without a backdrop (e.g. a remote
  /// session): Windows hides the caption (see [enableImmersiveTitleBar]);
  /// macOS makes the title bar transparent and leaves the traffic lights
  /// over the content. Returns whether it took effect.
  /// [barHeight]: height of the app's own top bar; macOS centres the
  /// traffic lights in it.
  /// [immersiveFullScreen] hides the macOS menu bar and Dock during full screen.
  static Future<bool> hideTitleBar({
    double barHeight = 0,
    bool immersiveFullScreen = false,
  }) async {
    if (kIsWeb) return false;
    if (defaultTargetPlatform == TargetPlatform.windows || defaultTargetPlatform == TargetPlatform.linux) return enableImmersiveTitleBar();
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return await _call<bool>('hideTitleBar', {
        'height': barHeight,
        'immersiveFullScreen': immersiveFullScreen,
      }) ?? false;
    }
    return false;
  }

  /// Follows the app's light/dark mode (window chrome and material tint).
  static Future<void> setDark(bool dark) async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>('setDark', {'dark': dark});
    } on MissingPluginException {
      // Not available: nothing to update.
    } on PlatformException {
      // Ignore: the window keeps its previous appearance.
    }
  }

  /// Windows general preferences: `{launchAtLogin: bool}`.
  static Future<Map<String, Object?>?> winPreferences() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return null;
    try {
      return await _channel.invokeMapMethod<String, Object?>('winPreferences');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static Future<Map<String, Object?>?> winSetLaunchAtLogin(bool enabled) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return null;
    return await _channel.invokeMapMethod<String, Object?>(
      'winSetLaunchAtLogin',
      enabled,
    );
  }

  /// What closing the main window does on Windows and Linux: `tray` or `quit`.
  static Future<void> setCloseAction(String action) =>
      _channel.invokeMethod<void>('setCloseAction', action);

  /// Tells the user the app is still running after its window was hidden.
  static Future<void> showTrayHint(String title, String body) =>
      _call<void>('showTrayHint', {'title': title, 'body': body});
}

/// One tab of [ORNativeTabBar].
@immutable
class ORNativeTabItem {
  const ORNativeTabItem({required this.label, required this.icon, required this.selectedIcon});

  final String label;
  final IconData icon;
  final IconData selectedIcon;

  Map<String, Object?> toMap() => {
    'label': label,
    'icon': icon.codePoint,
    'selectedIcon': selectedIcon.codePoint,
  };
}

/// The system `UITabBar` (Liquid Glass on iOS 26), embedded as a platform
/// view. On every other host it builds [fallback] instead, so callers can
/// always use it.
class ORNativeTabBar extends StatefulWidget {
  const ORNativeTabBar({
    super.key,
    required this.items,
    required this.index,
    required this.onChanged,
    required this.fallback,
    this.enabled = true,
    this.height = 84,
    this.tint,
    this.dark,
  });

  /// Selected item colour (the app's accent); system blue when null.
  final Color? tint;

  /// Explicit interface style (`true` = dark, `false` = light); follows system when null.
  final bool? dark;

  final List<ORNativeTabItem> items;
  final int index;
  final ValueChanged<int> onChanged;

  /// Flutter-drawn tab bar used when the native one is unavailable.
  final WidgetBuilder fallback;

  /// Set false to force [fallback] (e.g. when the host is below iOS 26).
  final bool enabled;
  final double height;

  @override
  State<ORNativeTabBar> createState() => _OUNativeTabBarState();
}

class _OUNativeTabBarState extends State<ORNativeTabBar> {
  MethodChannel? _view;
  Animation<double>? _secondaryAnimation;
  bool _routeIsCurrent = true;
  late List<String> _syncedLabels = [for (final i in widget.items) i.label];

  Map<String, Object?> _currentParams() => {
    'items': [for (final i in widget.items) i.toMap()],
    'index': widget.index,
    'tint': widget.tint?.toARGB32(),
    'dark': widget.dark,
  };

  bool get _native => widget.enabled && !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  bool get _coveredByModalOrTransition {
    if (!_routeIsCurrent) return true;
    final animation = _secondaryAnimation;
    return animation != null && animation.status != AnimationStatus.dismissed;
  }

  void _onSecondaryStatus(AnimationStatus status) {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    _routeIsCurrent = route?.isCurrent ?? true;
    final next = route?.secondaryAnimation;
    if (next != _secondaryAnimation) {
      _secondaryAnimation?.removeStatusListener(_onSecondaryStatus);
      _secondaryAnimation = next;
      _secondaryAnimation?.addStatusListener(_onSecondaryStatus);
    }
  }

  @override
  void didUpdateWidget(ORNativeTabBar old) {
    super.didUpdateWidget(old);
    if (old.index != widget.index) {
      _view?.invokeMethod<void>('setIndex', widget.index);
    }
    if (old.tint != widget.tint && widget.tint != null) {
      _view?.invokeMethod<void>('setTint', widget.tint!.toARGB32());
    }
    if (old.dark != widget.dark) {
      _view?.invokeMethod<void>('setDark', widget.dark);
    }
    final labels = [for (final i in widget.items) i.label];
    if (!listEquals(old.items.map((i) => i.label).toList(), labels)) {
      _syncedLabels = labels;
      _view?.invokeMethod<void>('setItems', [for (final i in widget.items) i.toMap()]);
    }
  }

  void _created(int id) {
    if (!mounted) return;
    final ch = MethodChannel('openremote_native/tabbar_$id');
    ch.setMethodCallHandler((call) async {
      if (mounted && call.method == 'selected') widget.onChanged(call.arguments as int);
    });
    _view = ch;
    final labels = [for (final i in widget.items) i.label];
    if (!listEquals(_syncedLabels, labels)) {
      _syncedLabels = labels;
      ch.invokeMethod<void>('setItems', [for (final i in widget.items) i.toMap()]);
    }
    ch.invokeMethod<void>('setIndex', widget.index);
    if (widget.tint != null) {
      ch.invokeMethod<void>('setTint', widget.tint!.toARGB32());
    }
    ch.invokeMethod<void>('setDark', widget.dark);
  }

  @override
  void dispose() {
    _secondaryAnimation?.removeStatusListener(_onSecondaryStatus);
    _view?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_native) return widget.fallback(context);
    if (_coveredByModalOrTransition) {
      _view?.setMethodCallHandler(null);
      _view = null;
      return SizedBox(height: widget.height);
    }
    _syncedLabels = [for (final i in widget.items) i.label];
    return Center(
      heightFactor: 1,
      child: SizedBox(
        width: MediaQuery.sizeOf(context).width >= 600 ? 440 : double.infinity,
        height: widget.height,
        child: UiKitView(
          viewType: 'openremote_native/tabbar',
          creationParams: _currentParams(),
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _created,
        ),
      ),
    );
  }
}
