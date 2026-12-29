// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../keyboard.dart';
import 'session_coordinator.dart';
import 'session_hint.dart';
import 'session_ipc_protocol.dart';
import 'session_viewport_canvas.dart';
import 'session_window_shell.dart';
import 'windows_hdr_viewport.dart';

bool get usesSessionViews =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);

Future<void> mountSessionView(int hwnd) async {
  final engine = WidgetsBinding.instance.platformDispatcher.engineId;
  if (engine != null) {
    await const MethodChannel('openremote_native/mount')
        .invokeMethod<void>('attach', [hwnd, engine]);
  }
}

/// Only the main view owns the viewer. Secondary views share its registrar,
/// keyboard settings and coordinator, but each owns a navigator and focus tree.
class SessionViews extends StatefulWidget {
  const SessionViews({
    super.key,
    required this.coordinator,
    required this.child,
  });
  final SessionCoordinator coordinator;
  final Widget child;
  @override
  State<SessionViews> createState() => _SessionViewsState();
}

class _SessionViewsState extends State<SessionViews>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeMetrics() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final main = View.of(context);
    return ViewAnchor(
      view: ViewCollection(
        views: [
          for (final view in main.platformDispatcher.views)
            if (view != main)
              View(
                key: ObjectKey(view),
                view: view,
                child: SessionEngineView(
                  coordinator: widget.coordinator,
                  channel: MethodChannel(
                    'openremote_native/viewport/${view.viewId}',
                  ),
                  theme: Theme.of(context),
                  locale: Localizations.localeOf(context),
                  profile: ORPlatformScope.of(context),
                ),
              ),
        ],
      ),
      child: widget.child,
    );
  }
}

Map<String, Object?>? viewportInput(
  WindowViewportState vp,
  Map<String, Object?> event,
) {
  if (event['kind'] == 'move-relative' ||
      event['atPointer'] == true ||
      (event['kind'] == 'touch' && event['tc'] == true)) {
    return event;
  }
  if (vp.kind == ViewportKind.appWindow && vp.windowId != 0) {
    return {...event, 'targetWindow': vp.windowId, 'windowEpoch': vp.epoch};
  }
  if (vp.kind != ViewportKind.display || vp.displayId == null) return null;
  return {
    ...event,
    if (event.containsKey('x') || event['kind'] == 'touch') ...{
      'targetDisplay': vp.displayId,
      'multiScreenEpoch': vp.epoch,
    },
  };
}

class _ViewClient extends LocalSessionClient {
  _ViewClient(super.coordinator, WindowViewportState initial, this.close)
    : viewport = ValueNotifier(initial);
  final VoidCallback close;
  @override
  final ValueNotifier<WindowViewportState> viewport;
  @override
  Future<void> detach({required String reason}) async => close();
  @override
  void dispose() => viewport.dispose();
}

class SessionEngineView extends StatefulWidget {
  const SessionEngineView({
    super.key,
    required this.coordinator,
    required this.channel,
    required this.theme,
    required this.locale,
    required this.profile,
  });
  final SessionCoordinator coordinator;
  final MethodChannel channel;
  final ThemeData theme;
  final Locale locale;
  final ORPlatformProfile profile;
  @override
  State<SessionEngineView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionEngineView> {
  final full = ValueNotifier(false), maximized = ValueNotifier(false);
  final ball = GlobalKey(), network = GlobalKey(), mic = GlobalKey();
  final pointerLockBanner = GlobalKey();
  final canvas = GlobalKey<SessionViewportCanvasState>();
  late final SessionCoordinator session = widget.coordinator;
  late final Listenable changes = Listenable.merge([
    session.multiScreen,
    session.remoteWindows,
    session.stats,
  ]);
  _ViewClient? client;
  String? id;
  int? texture, windowId;
  bool backdrop = false, menu = false, menuOpen = false;
  bool? nativeVisible;

  @override
  void initState() {
    super.initState();
    changes.addListener(refresh);
    widget.channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'texture') {
        texture = call.arguments as int;
        refresh();
      }
      if (call.method == 'state') update(call.arguments as Map);
      if (call.method == 'focus') canvas.currentState?.focusCanvas();
    });
    unawaited(initialize());
  }

  Future<void> initialize() async {
    try {
      final state = await widget.channel.invokeMapMethod<Object?, Object?>(
        'state',
      );
      if (!mounted || state == null) return;
      id = "${state['app'] == true ? 'window' : 'display'}:${state['slot']}";
      texture = state['texture'] as int?;
      windowId = state['windowId'] as int?;
      backdrop = state['nativeBackdrop'] == true;
      update(state);
      refresh();
    } on MissingPluginException {
      // The native host closed before its first Flutter frame.
    }
  }

  void update(Map state) {
    full.value = state['full'] == true;
    maximized.value = state['maximized'] == true;
  }

  void action(String name) {
    if (mounted) widget.channel.invokeMethod<void>(name).ignore();
  }

  void refresh() {
    if (id == null || !mounted) return;
    final vp = session.viewportStateFor(id!);
    if (vp == null ||
        (vp.kind == ViewportKind.display && vp.displayId == null) ||
        (vp.kind == ViewportKind.appWindow &&
            windowId != null &&
            vp.windowId != windowId)) {
      return;
    }
    final value = vp.copyWith(
      streamToken: '$id/${vp.epoch}',
      textureId:
          texture ??
          (vp.slot == 0
              ? session.multiScreen.sessionViewer?.textureId
              : vp.textureId),
    );
    if (client == null) {
      setState(
        () => client = _ViewClient(session, value, () => action('close')),
      );
    } else {
      client!.viewport.value = value;
    }
  }

  void input(String token, Map<String, Object?> event) {
    final vp = client?.viewport.value;
    if (vp == null || vp.streamToken != token) return;
    final current = session.viewportStateFor(vp.viewportId);
    if (current == null ||
        current.epoch != vp.epoch ||
        current.windowId != vp.windowId ||
        current.displayId != vp.displayId) {
      return;
    }
    final payload = viewportInput(vp, event);
    if (payload != null) session.multiScreen.sessionViewer?.input(payload);
  }

  @override
  void dispose() {
    changes.removeListener(refresh);
    widget.channel.setMethodCallHandler(null);
    client?.dispose();
    full.dispose();
    maximized.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final local = client;
    if (local == null) return const SizedBox.shrink();
    return ORWindowActions(
      drag: () => action('drag'),
      toggle: () => action('maximize'),
      minimize: () => action('minimize'),
      close: () => action('close'),
      maximized: maximized,
      child: ORPlatformScope(
        profile: widget.profile.withNativeBackdrop(backdrop),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: widget.theme,
          locale: widget.locale,
          supportedLocales: const [Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => Material(
            type: MaterialType.transparency,
            child: child,
          ),
          home: Focus(
            onKeyEvent: (_, event) {
              if (event.logicalKey != LogicalKeyboardKey.f11 &&
                  !(full.value &&
                      event.logicalKey == LogicalKeyboardKey.escape)) {
                return KeyEventResult.ignored;
              }
              if (event is KeyDownEvent) action('full');
              return KeyEventResult.handled;
            },
            child: SessionWindowShell(
              client: local,
              fullScreenListenable: full,
              onToggleFullScreen: () => action('full'),
              securityOverride: session.security,
              unlockOverride: session.unlock,
              onPictureFocusRequested: () => canvas.currentState?.focusCanvas(),
              trailing: const ORWindowCaptionButtons(maximize: true),
              hdrFloatingBallKey: ball,
              hdrNetworkOverlayKey: network,
              hdrMicrophoneButtonKey: mic,
              onMenuOpenChanged: (value) {
                if (mounted && menuOpen != value) {
                  setState(() => menuOpen = value);
                }
              },
              onMenuMountedChanged: (value) {
                if (mounted && menu != value) setState(() => menu = value);
              },
              videoBuilder: (context, shared, vp, showBar) {
                final t = vp.textureId;
                if (t == null) return const SizedBox.shrink();
                Widget surface = Texture(textureId: t);
                if (defaultTargetPlatform == TargetPlatform.windows) {
                  final routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
                  surface = WindowsHdrViewport(
                    visible: routeCurrent && !menu && !vp.minimized && !vp.secureDesktop,
                    exclusions: [ball, mic, network, pointerLockBanner, sessionHintKey],
                    onVisibility: (visible) {
                      if (nativeVisible == visible) return;
                      nativeVisible = visible;
                      action(visible ? 'picture' : 'texture');
                    },
                    child: surface,
                  );
                }
                return SessionViewportCanvas(
                  key: canvas,
                  fullScreen: !showBar,
                  shared: shared,
                  viewport: vp,
                  keyboard: session.keyboard,
                  pointerLockBlocked: menuOpen || menu,
                  pointerLockBannerKey: pointerLockBanner,
                  nativeViewOverride: surface,
                  inputSenderOverride: input,
                  onAppWindowFocus: vp.kind == ViewportKind.appWindow
                      ? () => unawaited(
                          local.dispatch(
                            SessionCommand.focusRemoteWindow(vp.slot, vp.epoch),
                          ),
                        )
                      : null,
                  onLocalShortcut: (shortcut) {
                    if (shortcut == LocalShortcut.nextDisplay) {
                      unawaited(local.dispatch(SessionCommand.nextDisplay()));
                    }
                    if (shortcut == LocalShortcut.fullScreen) action('full');
                    if (shortcut == LocalShortcut.toggleView) {
                      unawaited(
                        local.dispatch(
                          SessionCommand.setViewMode(!shared.viewOnly),
                        ),
                      );
                    }
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
