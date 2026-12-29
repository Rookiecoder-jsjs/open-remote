// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'macos_app.dart';
import 'pages/controlled.dart' show platformOf;
import 'permissions.dart';
import 'state.dart';
import 'strings.dart';

/// Root navigator, for dialogs raised by app state (incoming requests).
final rootNavigatorKey = GlobalKey<NavigatorState>();

/// Asks the user about incoming requests ("… 请求远程控制本机") and explains
/// missing permissions. Sits above the navigator.
class IncomingRequestListener extends StatefulWidget {
  const IncomingRequestListener({
    super.key,
    required this.state,
    required this.child,
  });
  final AppState state;
  final Widget child;

  @override
  State<IncomingRequestListener> createState() =>
      _IncomingRequestListenerState();
}

class _IncomingRequestListenerState extends State<IncomingRequestListener> {
  IncomingRequest? _shown;
  NavigatorState? _requestNavigator;
  Route<dynamic>? _activeRequestRoute;
  bool _problemShown = false;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_changed);
  }

  @override
  void dispose() {
    widget.state.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final g = widget.state;
    final navigator = rootNavigatorKey.currentState;
    if (navigator == null) return;
    if (_shown != null && !identical(_currentRequest(_shown!), _shown)) {
      final route = _activeRequestRoute;
      if (route != null && route.isActive) {
        _requestNavigator?.removeRoute(route);
      }
      _shown = null;
      _activeRequestRoute = null;
    }
    final request = g.pendingRequest;
    if (_shown == null && request != null) {
      _shown = request;
      _requestNavigator = navigator;
      unawaited(_ask(navigator.context, request));
      if (MacApp.supported) unawaited(MacApp.showIncomingRequest());
    }
    final problem = g.hostProblem;
    if (problem != null && !_problemShown) {
      _problemShown = true;
      unawaited(_explain(navigator.context, problem));
    }
  }

  IncomingRequest? _currentRequest(IncomingRequest request) =>
      request.tool != null
      ? widget.state.incomingTool
      : request.terminalId != null
      ? widget.state.incomingTerminal
      : request.files
      ? widget.state.incomingFilesRequest
      : widget.state.incomingRequest;

  Future<void> _ask(BuildContext context, IncomingRequest request) async {
    final g = widget.state;
    final answer = await showOUDialog<String>(
      context,
      builder: (context) {
        if (identical(_shown, request)) {
          _activeRequestRoute = ModalRoute.of(context);
        }
        final s = S.of(context);
        final baseName = request.name.isEmpty
            ? (request.assist ? s.externalAssist : s.unknownDevice)
            : request.name;
        final displayName = request.local
            ? '$baseName · ${s.lanPairTitle}'
            : request.assist && request.requesterUser.isNotEmpty
            ? '$baseName (${request.requesterUser})'
            : baseName;
        final tool = request.tool;
        final assistHint = request.verified
            ? s.incomingAssistVerifiedHint
            : s.incomingAssistUnverifiedHint;
        final (title, hint, grant) = switch (tool) {
          HostTool.restart => (
            s.restartDevice,
            s.incomingPowerTool(displayName, s.restartDevice),
            'allow',
          ),
          HostTool.shutdown => (
            s.shutdownDevice,
            s.incomingPowerTool(displayName, s.shutdownDevice),
            'allow',
          ),
          HostTool.map => (
            s.portMapping,
            s.incomingPortMapping(displayName, request.port!),
            'allow',
          ),
          HostTool.catalog => (
            s.quickLaunch,
            s.lanShareApps(displayName),
            'allow',
          ),
          null when request.terminalId != null => (
            s.incomingTerminal(displayName),
            request.local ? s.lanTerminalHint : s.incomingTerminalHint,
            'terminal',
          ),
          null when request.files => (
            s.incomingFiles(displayName),
            request.assist
                ? '$assistHint\n${s.incomingFilesHint}'
                : s.incomingFilesHint,
            'files',
          ),
          null when request.assist => (
            request.control
                ? s.incomingAssistControl(displayName)
                : s.incomingAssistView(displayName),
            assistHint,
            request.control ? 'control' : 'view',
          ),
          null => (
            request.control
                ? s.incomingControl(displayName)
                : s.incomingView(displayName),
            request.replacing
                ? (request.local ? s.lanReplaceHint : s.accountReplaceHint)
                : s.incomingHint,
            request.control ? 'control' : 'view',
          ),
        };
        final platform = platformOf(request.platform);
        return ORDialog(
          title: title,
          icon: platform.glyph,
          hero: platform == ORDevicePlatform.linux
              ? ORPlatformIcon(platform: platform, size: 56)
              : null,
          width: 420,
          closeTooltip: s.deny,
          actions: [
            ORButton(
              label: s.deny,
              variant: ORButtonVariant.secondary,
              onPressed: () => Navigator.pop(context, 'deny'),
            ),
            if (request.control)
              ORButton(
                label: s.acceptViewOnly,
                variant: ORButtonVariant.secondary,
                onPressed: () => Navigator.pop(context, 'view'),
              ),
            ORButton(
              label: s.accept,
              variant: tool == HostTool.restart || tool == HostTool.shutdown
                  ? ORButtonVariant.danger
                  : ORButtonVariant.primary,
              onPressed: () => Navigator.pop(context, grant),
            ),
          ],
          child: Text(hint, style: context.or.text.label),
        );
      },
    );
    if (!mounted ||
        !identical(_shown, request) ||
        !identical(_currentRequest(request), request)) {
      return;
    }
    _shown = null;
    _activeRequestRoute = null;
    if (request.files) {
      await g.answerFilesRequest(answer == 'files');
    } else {
      await g.answerRequest(answer ?? 'deny', request: request);
    }
  }

  Future<void> _explain(BuildContext context, String problem) async {
    await showPermissionGuideDialog(
      context,
      kind: problem == 'permission-screen'
          ? HostPermissionKind.screen
          : HostPermissionKind.input,
    );
    _problemShown = false;
    widget.state.clearHostProblem();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
