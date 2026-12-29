// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../logging/export_tile.dart';
import '../../strings.dart';
import 'session_hint.dart';
import 'stream_stall_monitor.dart';

/// An in-session popup, so the viewer can continue using the remote screen.
class StreamStallPopup extends StatefulWidget {
  const StreamStallPopup({
    super.key,
    required this.monitor,
    this.hostPlatform,
    this.cardKey,
  });

  final StreamStallMonitor monitor;
  final String? hostPlatform;
  final GlobalKey? cardKey;

  @override
  State<StreamStallPopup> createState() => _StreamStallPopupState();
}

class _StreamStallPopupState extends State<StreamStallPopup> {
  bool _sharing = false;
  bool _failed = false;
  String? _exportedName;

  bool get _isMobile =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _shareLogs() async {
    setState(() {
      _sharing = true;
      _failed = false;
    });
    try {
      String? version;
      try {
        final info = await PackageInfo.fromPlatform();
        version = '${info.version}+${info.buildNumber}';
      } on MissingPluginException {
        // A version is optional when package metadata isn't available.
      } on PlatformException {
        // Optional metadata.
      }
      if (!mounted) return;
      final report = widget.monitor.report(
        viewerPlatform: defaultTargetPlatform.name,
        hostPlatform: widget.hostPlatform,
        appVersion: version,
      );
      if (report == null) return;
      final exported = await exportDiagnosticLogs(
        context,
        confirm: false,
        stallSnapshot: report,
      );
      if (!mounted) return;
      if (exported == null) {
        setState(() => _failed = true);
      } else if (!_isMobile) {
        setState(() => _exportedName = exported);
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.monitor,
    builder: (context, _) {
      final reason = widget.monitor.notice;
      if (reason == null) return const SizedBox.shrink();
      final s = S.of(context);
      final text = context.or.text;
      final exported = _exportedName;
      return Center(
        child: SessionCardSurface(
          key: widget.cardKey,
          maxWidth: 340,
          padding: const EdgeInsets.all(ORSpace.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    SessionHintKind.network.icon,
                    size: 16,
                    color: SessionHintKind.network.color,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        reason == StreamStallReason.bandwidthDrop
                            ? s.streamBandwidthDropped
                            : s.streamStallDetected,
                        style: text.bodyStrong.copyWith(fontSize: 13, color: Colors.white),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ORSpace.xs),
              Text(
                exported != null
                    ? s.logsExported(exported)
                    : _failed
                    ? s.shareLogsFailed
                    : s.streamStallDetails,
                style: text.body.copyWith(fontSize: 12, color: Colors.white),
              ),
              const SizedBox(height: ORSpace.sm),
              Wrap(
                spacing: ORSpace.sm,
                runSpacing: ORSpace.xs,
                children: [
                  if (exported == null)
                    SessionCardButton(
                      label: _sharing ? s.sharingLogs : s.shareLogs,
                      onTap: _sharing ? null : _shareLogs,
                    ),
                  SessionCardButton(
                    label: s.close,
                    onTap: _sharing
                        ? null
                        : () {
                            setState(() {
                              _exportedName = null;
                              _failed = false;
                            });
                            widget.monitor.dismiss();
                          },
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  );
}
