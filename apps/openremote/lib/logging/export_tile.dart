// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/diagnostic_io.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'app_logger.dart';
import 'export.dart';

@visibleForTesting
Future<String?> Function(
  BuildContext context, {
  required bool confirm,
  String? stallSnapshot,
})? debugExportDiagnosticLogsOverride;

class ExportTile extends StatefulWidget {
  const ExportTile({super.key});
  @override
  State<ExportTile> createState() => _ExportTileState();
}

Future<int> _usage() async {
  final path = DiagnosticIO.instance.directory;
  if (path == null) return 0;
  return Isolate.run(
    () => logFiles(Directory(path)).fold<int>(0, (n, f) => n + f.lengthSync()),
  );
}

Future<Bundle> _prepare({String? stallSnapshot}) async {
  await DiagnosticIO.instance
      .drain()
      .timeout(const Duration(milliseconds: 500), onTimeout: () {});
  final path = DiagnosticIO.instance.directory;
  String version = 'unknown';
  String build = 'unknown';
  try {
    final info = await PackageInfo.fromPlatform();
    version = info.version;
    build = info.buildNumber;
  } on MissingPluginException {
    // Optional metadata in test environments.
  } on PlatformException {
    // Optional metadata.
  }
  Map<String, Object?>? details;
  try {
    details = await OpenRemoteNative.deviceDetails();
  } on MissingPluginException {
    // Optional metadata in test environments.
  } on PlatformException {
    // Optional metadata.
  }
  const commit = String.fromEnvironment('OPENREMOTE_GIT_COMMIT');
  final metadata = <String, Object>{
    'version': version,
    'build': build,
    'commit': RegExp(r'^[a-f0-9]{7,40}$').hasMatch(commit) ? commit : 'unknown',
    'os': Platform.operatingSystem,
    'osVersion':
        RegExp(r'\d+(?:\.\d+){0,2}')
            .firstMatch(Platform.operatingSystemVersion)?[0] ??
        'unknown',
    'gpuDriverVersion':
        RegExp(r'^\d{1,5}(?:\.\d{1,5}){1,3}$')
            .stringMatch('${details?['gpuDriverVersion']}') ??
        'unknown',
    for (final field in ['cpu', 'gpu'])
      field:
          RegExp(
            r'Apple M\d(?: Pro| Max| Ultra)?|(?:NVIDIA )?GeForce RTX \d{4}|NVIDIA|AMD|Intel|Adreno|Mali|Radeon|Snapdragon',
          ).firstMatch('${details?[field]}')?[0] ??
          'unknown',
    'uiFrameSummary': AppLogger.frames.summary(),
    'dropped': DiagnosticIO.instance.dropped,
  };
  final snapshot = stallSnapshot ?? AppLogger.stall?.call();
  return Isolate.run(() => buildBundle(path, metadata, snapshot));
}

/// Packages sanitized local logs (including any active stall snapshot) and
/// shares them via the system share sheet on mobile or reveals the archive on
/// desktop. Returns the exported file name, or `null` if cancelled.
Future<String?> exportDiagnosticLogs(
  BuildContext context, {
  bool confirm = true,
  String? stallSnapshot,
}) async {
  if (debugExportDiagnosticLogsOverride case final override?) {
    return override(context, confirm: confirm, stallSnapshot: stallSnapshot);
  }
  final zh = Localizations.localeOf(context).languageCode == 'zh';
  final title = zh ? '导出诊断日志' : 'Export diagnostic logs';
  final mobile =
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);
  final bundle = await _prepare(stallSnapshot: stallSnapshot);
  if (!context.mounted) return null;
  if (confirm) {
    final sizeLabel = bundle.bytes.length >= mib
        ? '${(bundle.bytes.length / mib).toStringAsFixed(1)} MB'
        : '${(bundle.bytes.length / 1024).toStringAsFixed(1)} KB';
    final ok = await showOUDialog<bool>(
      context,
      builder: (ctx) => ORDialog(
        width: 420,
        title: title,
        actions: [
          ORButton(
            label: zh ? '取消' : 'Cancel',
            variant: ORButtonVariant.secondary,
            onPressed: () => Navigator.pop(ctx),
          ),
          ORButton(
            label: mobile ? (zh ? '分享' : 'Share') : (zh ? '保存' : 'Save'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              zh
                  ? '只在本机打包，不包含画面、输入内容、账号与网络地址。'
                  : 'Created locally. Excludes screen content, input, accounts and network addresses.',
              style: ctx.or.text.body.copyWith(
                color: ctx.or.colors.textSecondary,
              ),
            ),
            const SizedBox(height: ORSpace.md),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: Text(
                  ['$sizeLabel (${bundle.bytes.length} B)', ...bundle.names]
                      .join('\n'),
                  style: ctx.or.text.caption.copyWith(
                    color: ctx.or.colors.textSecondary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return null;
  }
  final stamp = DateTime.now()
      .toIso8601String()
      .substring(0, 19)
      .replaceAll(RegExp('[-:]'), '')
      .replaceFirst('T', '-');
  final name = 'openremote-diag-$stamp.zip';
  if (mobile) {
    final android = defaultTargetPlatform == TargetPlatform.android;
    final root = android
        ? await getApplicationSupportDirectory()
        : await getApplicationDocumentsDirectory();
    final folder = await Directory('${root.path}/Transfers/Diagnostics')
        .create(recursive: true);
    final file = await File('${folder.path}/$name').writeAsBytes(bundle.bytes);
    if (android) {
      await const MethodChannel('openremote/session_window')
          .invokeMethod<void>('shareTransferFile', file.path);
    } else {
      await const MethodChannel('openremote/downloads')
          .invokeMethod<void>('share', {'location': file.path});
    }
  } else {
    final folder =
        await getDownloadsDirectory() ??
        await getApplicationDocumentsDirectory();
    await folder.create(recursive: true);
    final file = await File('${folder.path}/$name').create(exclusive: true);
    await file.writeAsBytes(bundle.bytes);
    await OpenRemoteNative.revealInFileManager(file.path);
  }
  return name;
}

class _ExportTileState extends State<ExportTile> {
  final _size = _usage();
  bool _busy = false;
  bool get zh => Localizations.localeOf(context).languageCode == 'zh';
  String get title => zh ? '导出诊断日志' : 'Export diagnostic logs';

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    future: _size,
    builder: (context, s) => ORListRow(
      // Phone and tablet rows carry a line icon and a chevron; desktop rows
      // have no icon and end in a button.
      icon: context.or.metrics.isMobileLayout ? AppIcons.notes : null,
      plainIcon: true,
      showChevron: context.or.metrics.isMobileLayout,
      title: title,
      subtitle: context.or.metrics.isMobileLayout
          ? null
          : '${zh ? "最近 7 天" : "Last 7 days"} · ${((s.data ?? 0) / mib).toStringAsFixed(1)} MB',
      onTap: _busy ? null : _export,
      trailing: context.or.metrics.isMobileLayout
          ? null
          : ORButton(
              label: zh ? '导出' : 'Export',
              variant: ORButtonVariant.secondary,
              size: ORButtonSize.small,
              onPressed: _busy ? null : _export,
            ),
    ),
  );

  Future<void> _export() async {
    setState(() => _busy = true);
    try {
      final name = await exportDiagnosticLogs(context);
      if (name != null &&
          mounted &&
          defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS) {
        showOUToast(
          context,
          zh ? '已保存：$name' : 'Saved: $name',
        );
      }
    } catch (_) {
      if (mounted) {
        showOUToast(
          context,
          zh ? '诊断日志导出失败' : 'Could not export diagnostics',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
