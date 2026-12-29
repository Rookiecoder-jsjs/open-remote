// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';

import '../pages/remote_screen.dart';
import '../pages/session/session_displays.dart';
import '../pages/session/session_multiscreen.dart';
import '../pages/session/session_security.dart';
import '../pages/session/session_windows.dart';

/// A command the control interface rejects; the message goes back to the
/// command line as is.
class CtlError implements Exception {
  CtlError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What session commands need from a session page: the desktop
/// [RemoteScreenState] and the phone session page both provide it.
abstract interface class CtlScreen {
  bool get mounted;
  BuildContext get context;
  ORRemoteViewer? get viewer;
  RemotePhase get phase;
  void reconnect();
  String? get error;
  bool get canControl;
  Size? get videoSize;
  ValueListenable<RemoteStats>? get ctlStats;
  SessionDisplays? get ctlDisplays;
  SessionMultiScreen? get ctlMultiScreen;
  SessionSecurity? get ctlSecurity;
  SessionWindows? get ctlWindows;
  String get ctlMode;
  void setVideoFormat(Size limit, int fps, {bool fixedSize = false});
  void setDisplayMode(String mode);
  void setBitrate(int? bitrate);

  /// Switch the host's current (virtual) display to this pixel size and
  /// refresh rate, as the display menu does; null when the request was sent.
  String? setDisplayTiming(int width, int height, int refreshMilliHz);
}

/// Optional desktop mouse-mode and pointer-lock control interface exposed by
/// [RemoteScreenState] for `open-remote ctl`.
abstract interface class CtlDesktopMouse {
  bool get ctlLocalCursor;
  bool get ctlPointerLocked;
  void setCtlLocalCursor(bool local);
  Future<bool> setCtlPointerLocked(bool locked);
}

/// Optional desktop native multi-touch control interface exposed by
/// [RemoteScreenState] for `open-remote ctl`.
abstract interface class CtlDesktopTouch {
  bool get ctlHostNativeTouch;
  bool get ctlNativeTouch;
  int get ctlActiveTouchCount;
  void setCtlNativeTouch(bool enabled);
}

/// The remote sessions running in this Flutter engine, for `open-remote ctl`.
///
/// Every engine has its own registry: on macOS each session window is a
/// separate engine and on Windows each session window is a separate process.
/// The main window forwards session commands to those windows. Sessions
/// rendered in the main window are found here directly.
class SessionControl {
  SessionControl._();

  static final _screens = <String, CtlScreen>{};
  static final _events = StreamController<(String, Map<String, Object?>)>.broadcast();

  /// Device ids of the sessions in this engine.
  static List<String> get devices => _screens.keys.toList();

  static void attach(String device, CtlScreen screen) => _screens[device] = screen;

  static void reopen(String device) {
    final screen = _screens[device];
    if (screen == null || !screen.mounted) return;
    if (screen.phase == RemotePhase.failed || screen.phase == RemotePhase.ended) {
      screen.reconnect();
    }
  }

  static void detach(String device, CtlScreen screen) {
    if (!identical(_screens[device], screen)) return;
    _screens.remove(device);
    event(device, const {'kind': _closed});
  }

  static const _closed = 'ctl-session-closed';

  /// Stop the viewer while the window's Flutter engine can still release textures.
  static Future<void> stopViewer(String device) async {
    await _screens[device]?.viewer?.stop();
  }

  /// Every viewer event of every session, so commands can wait for replies.
  static void event(String device, Map<String, Object?> e) {
    if (_events.hasListener) _events.add((device, e));
  }

  /// Runs a session command: `{device, cmd, args}` → result.
  static Future<Object?> handle(Map<String, Object?> request) async {
    final device = request['device'] as String?;
    final cmd = request['cmd'] as String? ?? '';
    final args = (request['args'] as Map?)?.cast<String, Object?>() ?? const {};
    final screen = device == null ? null : _screens[device];
    if (device == null || screen == null || !screen.mounted) throw CtlError('没有和 $device 的会话');
    return _run(device, screen, cmd, args);
  }

  static Future<Object?> _run(String device, CtlScreen s, String cmd, Map<String, Object?> args) async {
    switch (cmd) {
      case 'session.info':
        return info(device, s);
      case 'session.stats':
        final stats = statsJson(s.ctlStats?.value);
        return stats;
      case 'session.multiscreen-stats':
        return _waitFor(device, {'multiscreen-stats'}, const Duration(seconds: 4));
      case 'session.multiscreen':
        return _multiScreen(device, s, args);
      case 'session.security':
        final security = _streaming(s).ctlSecurity;
        if (security == null) throw CtlError('当前会话不支持安全设置');
        if (args.containsKey('privacy') || args.containsKey('muted') || args.containsKey('restoreSound')) {
          String? nextPrivacy;
          bool? nextMuted;
          bool? nextRestoreSound;
          if (args.containsKey('privacy')) {
            final value = args['privacy'];
            if (value is! String || !const {'off', 'black', 'blur'}.contains(value)) {
              throw CtlError('无效的防窥模式');
            }
            if (!security.can('privacy') || (value == 'blur' && !security.can('blur'))) {
              throw CtlError('被控端不支持该防窥模式');
            }
            nextPrivacy = value;
          }
          if (args.containsKey('muted')) {
            final value = args['muted'];
            if (value is! bool) throw CtlError('无效的静音设置');
            if (!security.can('mute')) throw CtlError('被控端不支持静音');
            nextMuted = value;
          }
          if (args.containsKey('restoreSound')) {
            final value = args['restoreSound'];
            if (value is! bool) throw CtlError('无效的声音恢复设置');
            if (!security.can('mute') && !security.can('volume')) {
              throw CtlError('被控端不支持声音恢复');
            }
            nextRestoreSound = value;
          }
          final reply = _waitFor(device, const {'session-state'}, const Duration(seconds: 10));
          security.update(() {
            if (nextPrivacy != null) security.privacy = nextPrivacy;
            if (nextMuted != null) security.muted = nextMuted;
            if (nextRestoreSound != null) security.restoreSound = nextRestoreSound;
          });
          await reply;
        }
        return {
          'privacy': security.privacy,
          'autoLock': security.autoLock,
          'muted': security.muted,
          'restoreSound': security.restoreSound,
          'supports': security.supports?.toList() ?? const <String>[],
        };
      case 'session.windows':
        final rw = _streaming(s).ctlWindows;
        if (rw == null) throw CtlError('当前界面不支持按窗口远控');
        if (!rw.available) {
          return {'available': false, 'maxSlots': rw.maxSlots, 'windows': const [], 'streams': const []};
        }
        final reply = _waitFor(device, const {'window-list', 'window-error'}, const Duration(seconds: 8));
        rw.requestList();
        final e = await reply;
        if (e['kind'] == 'window-error') throw CtlError('${e['error'] ?? '获取窗口列表失败'}');
        return {
          'available': rw.available,
          'maxSlots': rw.maxSlots,
          'mainPaused': rw.mainPaused,
          'codec': rw.negotiatedCodec,
          'windows': [for (final w in rw.windows) w.toJson()],
          'streams': [for (final st in rw.streams) st.toJson()],
        };
      case 'session.window-open':
        final rw = _streaming(s).ctlWindows;
        if (rw == null || !rw.available) throw CtlError('被控端不支持单窗口远控');
        var windowId = (args['windowId'] as num?)?.toInt() ?? 0;
        final query = (args['query'] as String?)?.trim() ?? '';
        if (windowId == 0) {
          if (query.isEmpty) throw CtlError('缺少 windowId 或 query');
          if (rw.windows.isEmpty || args['refresh'] == true) {
            final listReply = _waitFor(device, const {'window-list', 'window-error'}, const Duration(seconds: 8));
            rw.requestList();
            final le = await listReply;
            if (le['kind'] == 'window-error') throw CtlError('${le['error'] ?? '获取窗口列表失败'}');
          }
          final lower = query.toLowerCase();
          final match = rw.windows.where((w) =>
              w.appName.toLowerCase().contains(lower) || w.title.toLowerCase().contains(lower)).firstOrNull;
          if (match == null) {
            throw CtlError('找不到匹配 "$query" 的远端窗口');
          }
          windowId = match.windowId;
        }
        final openFuture = _events.stream
            .where((r) {
              if (r.$1 != device) return false;
              final k = r.$2['kind'];
              if (k == 'window-error' || k == 'ended' || k == _closed) return true;
              if (k == 'window-state' && r.$2['streams'] is List) {
                for (final item in r.$2['streams'] as List) {
                  if (item is Map && (item['windowId'] as num?)?.toInt() == windowId) return true;
                }
              }
              return false;
            })
            .map((r) => r.$2)
            .first
            .timeout(const Duration(seconds: 10), onTimeout: () => throw CtlError('打开窗口超时'));
        rw.openWindow(windowId);
        final oe = await openFuture;
        if (oe['kind'] == 'window-error') throw CtlError('${oe['error'] ?? '打开窗口失败'}');
        if (oe['kind'] == 'ended' || oe['kind'] == _closed) throw CtlError('会话已结束');
        final opened = rw.streamForWindow(windowId);
        return {
          'opened': opened?.toJson(),
          'streams': [for (final st in rw.streams) st.toJson()],
        };
      case 'session.window-close':
        final rw = _streaming(s).ctlWindows;
        if (rw == null) throw CtlError('当前界面不支持按窗口远控');
        if (args['all'] == true) {
          for (final st in List<RemoteWindowStream>.from(rw.streams)) {
            rw.closeWindow(st.slot, st.epoch);
          }
          return {'closed': 'all'};
        }
        var slot = (args['slot'] as num?)?.toInt() ?? 0;
        final wid = (args['windowId'] as num?)?.toInt() ?? 0;
        final target = slot > 0 ? rw.streamForSlot(slot) : (wid != 0 ? rw.streamForWindow(wid) : null);
        if (target == null) throw CtlError('找不到已打开的窗口流');
        rw.closeWindow(target.slot, target.epoch);
        return {'closedSlot': target.slot, 'windowId': target.windowId};
      case 'session.window-resize':
        final rw = _controllable(s).ctlWindows;
        if (rw == null) throw CtlError('当前界面不支持按窗口远控');
        final slot = (args['slot'] as num?)?.toInt() ?? 0;
        final w = (args['width'] as num?)?.toInt() ?? 0;
        final h = (args['height'] as num?)?.toInt() ?? 0;
        if (slot < 1 || slot > SessionWindows.maxWindowSlots || w < 120 || h < 80) {
          throw CtlError('需要 slot(1..${SessionWindows.maxWindowSlots})、width、height');
        }
        final stream = rw.streamForSlot(slot);
        if (stream == null) throw CtlError('槽位 $slot 未打开窗口');
        rw.resizeLocalWindow(slot, w, h);
        return {'slot': slot, 'windowId': stream.windowId, 'width': w, 'height': h};
      case 'session.window-focus':
        final rw = _controllable(s).ctlWindows;
        if (rw == null) throw CtlError('当前界面不支持按窗口远控');
        final slot = (args['slot'] as num?)?.toInt() ?? 0;
        final stream = rw.streamForSlot(slot);
        if (stream == null) throw CtlError('槽位 $slot 未打开窗口');
        rw.focusWindow(stream.slot, stream.epoch);
        return {'slot': stream.slot, 'windowId': stream.windowId};
      case 'session.window-stats':
        final rw = _streaming(s).ctlWindows;
        if (rw == null) throw CtlError('当前界面不支持按窗口远控');
        final waitMs = (args['waitMs'] as num?)?.toInt() ?? 0;
        if (waitMs > 0 && rw.streams.isNotEmpty) {
          await Future<void>.delayed(Duration(milliseconds: waitMs.clamp(100, 5000)));
        }
        return {
          'available': rw.available,
          'maxSlots': rw.maxSlots,
          'mainPaused': rw.mainPaused,
          'codec': rw.negotiatedCodec,
          'streams': [for (final st in rw.streams) st.toJson()],
          'stats': [for (final entry in rw.stats.values) entry.toJson()],
        };
      case 'session.window-main-pause':
        final rw = _streaming(s).ctlWindows;
        if (rw == null || !rw.available) throw CtlError('当前界面不支持按窗口远控');
        final paused = args['paused'] == true;
        final pauseReply = _events.stream
            .where((r) => r.$1 == device && r.$2['kind'] == 'window-state' && r.$2['mainPaused'] == paused)
            .map((r) => r.$2)
            .first
            .timeout(const Duration(seconds: 5), onTimeout: () => <String, Object?>{'mainPaused': rw.mainPaused});
        rw.setMainPaused(paused);
        await pauseReply;
        return {'mainPaused': rw.mainPaused, 'streams': rw.streams.length};
      case 'session.window-frames':
        final viewer = _streaming(s).viewer!;
        return {'frames': await viewer.windowFrames()};
      case 'session.window-screenshot':
        final viewer = _streaming(s).viewer!;
        final slot = (args['slot'] as num?)?.toInt() ?? 0;
        if (slot < 1 || slot > SessionWindows.maxWindowSlots) {
          throw CtlError('需要 slot(1..${SessionWindows.maxWindowSlots})');
        }
        try {
          final shot = await viewer.screenshot(slot: slot);
          return {
            'slot': slot,
            'png': base64Encode(shot.png),
            'width': shot.width,
            'height': shot.height,
          };
        } on PlatformException catch (e) {
          throw CtlError('窗口截图失败：${e.message ?? e.code}');
        } on MissingPluginException {
          throw CtlError('此平台暂不支持窗口截图');
        }
      case 'session.modes':
        final st = s.ctlStats?.value;
        return {
          'mode': st?.mode,
          'modes': [
            for (final m in st?.modes ?? const <RemoteDisplayMode>[])
              {'id': m.id, 'width': m.width, 'height': m.height, 'pixelWidth': m.pixelWidth, 'pixelHeight': m.pixelHeight},
          ],
        };
      case 'session.displays':
        final displays = s.ctlDisplays;
        final currentId = displays?.active?.id;
        final screens = displays?.screens ?? const <SessionDisplay>[];
        return {
          'current': currentId,
          'busy': displays?.busy ?? false,
          'displays': [
            for (var i = 0; i < screens.length; i++)
              {
                'index': i + 1,
                'id': screens[i].id,
                'name': screens[i].name,
                'width': screens[i].size.width.round(),
                'height': screens[i].size.height.round(),
                'primary': screens[i].primary,
                'virtual': screens[i].virtual,
                'active': screens[i].id == currentId,
                if (screens[i].systemScale != null) 'systemScale': screens[i].systemScale,
                if (screens[i].scales.isNotEmpty) 'scales': screens[i].scales,
                if (screens[i].scale != null) 'scale': screens[i].scale,
                if (screens[i].refreshMilliHz != null)
                  'refreshMilliHz': screens[i].refreshMilliHz,
              },
          ],
        };
      case 'session.virtual-scale':
        final displays = _controllable(s).ctlDisplays;
        final stats = s.ctlStats?.value;
        if (displays == null || stats == null || displays.busy ||
            !displays.mac || displays.active?.virtual != true) {
          throw CtlError('需要可调整的 Mac 虚拟显示器');
        }
        final choice = displays.scaleChoices(stats).where((c) => c.percent == args['percent']).firstOrNull;
        if (choice == null) throw CtlError('不支持此缩放比例');
        if (choice.selected) return {'changed': false};
        if (!displays.canSetScale(choice)) throw CtlError('当前分辨率不支持此缩放比例');
        final reply = _waitFor(device, const {'display-confirmed', 'display-error'}, const Duration(seconds: 30));
        displays.applyScale(choice, s.setDisplayMode);
        final e = await reply;
        if (e['kind'] == 'display-error') throw CtlError('调整缩放失败：${e['error']}');
        return {'changed': true};
      case 'session.display':
        final rawQuery = args['display'];
        final query = rawQuery is num ? '${rawQuery.toInt()}' : (rawQuery is String ? rawQuery.trim() : '');
        if (query.isEmpty) throw CtlError('缺少显示器标识（id、序号、名称或 next，用 displays 查看）');
        final displays = _streaming(s).ctlDisplays;
        if (displays == null || !displays.ready) throw CtlError('被控端还没有上报显示器列表');
        if (displays.busy) throw CtlError('上一个显示器设置还在进行');
        final target = _resolveDisplay(displays, query);
        if (target.id == displays.active?.id) {
          return {
            'display': target.id,
            'name': target.name,
            'width': target.size.width.round(),
            'height': target.size.height.round(),
            'changed': false,
          };
        }
        final reply = _waitFor(device, const {'display-confirmed', 'display-error'}, const Duration(seconds: 15));
        displays.select(target);
        final e = await reply;
        if (e['kind'] == 'display-error') throw CtlError('切换显示器失败：${e['error'] ?? '被控端拒绝'}');
        return {
          'display': e['display'] ?? target.id,
          'name': target.name,
          'width': target.size.width.round(),
          'height': target.size.height.round(),
          'changed': true,
        };
      case 'session.mode':
        final mode = args['mode'];
        if (mode is! String) throw CtlError('缺少分辨率 id（用 modes 查看）');
        final st = _streaming(s).ctlStats?.value;
        if (st == null || !st.modes.any((m) => m.id == mode)) throw CtlError('被控端没有分辨率 $mode');
        if (st.mode == mode) return {'mode': mode, 'changed': false};
        if (st.pending) throw CtlError('上一个设置还在应用中');
        final reply = _waitFor(device, const {'mode-applied', 'mode-error'}, const Duration(seconds: 15));
        s.setDisplayMode(mode);
        final e = await reply;
        if (e['kind'] == 'mode-error') throw CtlError('切换分辨率失败：${e['error'] ?? '被控端拒绝'}');
        return {'mode': e['mode'], 'width': e['width'], 'height': e['height'], 'changed': true};
      case 'session.timing':
        // Host display mode, e.g. 3840x2160 @ 120 Hz.
        final w = args['width'], h = args['height'], hz = args['hz'];
        if (w is! num || h is! num || hz is! num) throw CtlError('需要 width、height、hz');
        final screen = _streaming(s);
        final reply = _waitFor(device, const {'display-confirmed', 'display-error'}, const Duration(seconds: 30));
        final error = screen.setDisplayTiming(w.toInt(), h.toInt(), (hz * 1000).round());
        if (error != null) throw CtlError(error);
        final e = await reply;
        if (e['kind'] == 'display-error') throw CtlError('切换显示模式失败：${e['error'] ?? '被控端拒绝'}');
        return {'width': w, 'height': h, 'hz': hz, 'confirmed': true};
      case 'session.format':
        final w = args['width'], h = args['height'], fps = args['fps'];
        if (w is! num || h is! num || fps is! num) throw CtlError('需要 width、height、fps');
        final st = _streaming(s).ctlStats?.value;
        if (st == null || !st.formatReady) throw CtlError('被控端不支持调整画面规格');
        if (st.pending) throw CtlError('上一个设置还在应用中');
        final reply = _waitFor(device, const {'video-applied', 'video-error'}, const Duration(seconds: 15));
        s.setVideoFormat(Size(w.toDouble(), h.toDouble()), fps.toInt(), fixedSize: args['fixedSize'] == true);
        final e = await reply;
        if (e['kind'] == 'video-error') throw CtlError('调整画面失败：${e['error'] ?? '被控端拒绝'}');
        return {'width': e['width'], 'height': e['height'], 'fps': e['fps']};
      case 'session.refresh':
        // Android: the display mode the session window asks for (0: system).
        final hz = (args['hz'] as num?)?.toInt() ?? 0;
        return {'refreshRate': await OpenRemoteNative.preferRefreshRate(hz)};
      case 'session.fullscreen':
        // This session window (the command reaches the window's own engine).
        final want = args['on'] as bool?;
        await OpenRemoteNative.watchFullScreen();
        if (want == null || want != OpenRemoteNative.fullScreen.value) {
          await OpenRemoteNative.toggleFullScreen();
        }
        return {'fullScreen': want ?? !OpenRemoteNative.fullScreen.value};
      case 'session.bitrate':
        final bps = args['bps'];
        if (bps != null &&
            (bps is! num || !bps.isFinite || bps < minSessionBitrate || bps > maxSessionBitrate)) {
          throw CtlError('码率须在 $minSessionBitrate 到 $maxSessionBitrate bps 之间，或使用 auto');
        }
        final value = bps is num ? bps.toInt() : null;
        _streaming(s);
        if (args['confirm'] == true) {
          final reply = _waitFor(device, const {'quality-applied', 'quality-error'}, const Duration(seconds: 15));
          s.setBitrate(value);
          final e = await reply;
          if (e['kind'] == 'quality-error') throw CtlError('调整码率失败：${e['error']}');
          return {'id': e['id'], 'bitrate': e['bitrate'], 'target': e['target']};
        }
        s.setBitrate(value);
        return {'bitrate': value};
      case 'session.input':
        final events = args['events'];
        if (events is! List || events.isEmpty) throw CtlError('缺少输入事件');
        final viewer = _controllable(s).viewer!;
        for (final e in events) {
          if (e is! Map) throw CtlError('输入事件格式不对');
          viewer.input(e.cast<String, Object?>());
        }
        return {'sent': events.length};
      case 'session.mouse':
        if (s is! CtlDesktopMouse) throw CtlError('当前界面不支持桌面鼠标模式控制');
        final mouse = s as CtlDesktopMouse;
        if (args.containsKey('localCursor')) {
          final value = args['localCursor'];
          if (value is! bool) throw CtlError('无效的 localCursor 参数');
          mouse.setCtlLocalCursor(value);
        }
        if (args.containsKey('locked')) {
          final value = args['locked'];
          if (value is! bool) throw CtlError('无效的 locked 参数');
          await mouse.setCtlPointerLocked(value);
        }
        return {
          'localCursor': mouse.ctlLocalCursor,
          'pointerLocked': mouse.ctlPointerLocked,
        };
      case 'session.touch':
        if (s is! CtlDesktopTouch) throw CtlError('当前界面不支持桌面原生触控控制');
        final touch = s as CtlDesktopTouch;
        if (args.containsKey('enabled')) {
          final value = args['enabled'];
          if (value is! bool) throw CtlError('无效的 enabled 参数');
          touch.setCtlNativeTouch(value);
        }
        return {
          'hostNativeTouch': touch.ctlHostNativeTouch,
          'nativeTouch': touch.ctlNativeTouch,
          'activeCount': touch.ctlActiveTouchCount,
        };
      case 'session.screenshot':
        final viewer = _streaming(s).viewer!;
        try {
          final shot = await viewer.screenshot();
          return {
            'png': base64Encode(shot.png),
            'width': shot.width,
            'height': shot.height,
          };
        } on PlatformException catch (e) {
          throw CtlError('截图失败：${e.message ?? e.code}');
        } on MissingPluginException {
          throw CtlError('此平台暂不支持远程画面截图');
        }
      case 'session.close':
        final route = ModalRoute.of(s.context);
        if (route == null) throw CtlError('这个会话不能从这里关闭');
        Navigator.of(s.context).removeRoute(route);
        return {'closed': device};
    }
    throw CtlError('未知命令 $cmd');
  }

  static Map<String, Object?> info(String device, CtlScreen s) => {
        'device': device,
        'mode': s.ctlMode,
        // Keep the existing CLI contract until a frame is available.
        'phase': s.phase == RemotePhase.preparingVideo ? 'connecting' : s.phase.name,
        'error': s.error,
        'control': s.canControl,
        'video': _size(s.videoSize),
        'display': s.ctlDisplays?.active?.id,
      };

  static SessionDisplay _resolveDisplay(SessionDisplays displays, String query) {
    final screens = displays.screens;
    if (query.toLowerCase() == 'next') {
      if (screens.length < 2) return displays.active ?? screens.first;
      final currentIndex = screens.indexWhere((d) => d.id == displays.active?.id);
      return screens[(currentIndex + 1) % screens.length];
    }
    for (final d in screens) {
      if (d.id == query) return d;
    }
    final index = int.tryParse(query);
    if (index != null && index >= 1 && index <= screens.length) {
      return screens[index - 1];
    }
    final lower = query.toLowerCase();
    final exact = screens.where((d) => d.name.toLowerCase() == lower).toList();
    if (exact.length == 1) return exact.single;
    final partial = screens.where((d) => d.name.toLowerCase().contains(lower)).toList();
    if (partial.length == 1) return partial.single;
    if (partial.isEmpty) throw CtlError('找不到显示器 $query（用 displays 查看）');
    throw CtlError('有多块显示器匹配 $query：${partial.map((d) => d.name).join('、')}');
  }

  static CtlScreen _streaming(CtlScreen s) {
    if (s.phase != RemotePhase.streaming || s.viewer == null) {
      throw CtlError('会话还没出画面（当前 ${s.phase.name}）');
    }
    return s;
  }

  static CtlScreen _controllable(CtlScreen s) {
    _streaming(s);
    if (!s.canControl) throw CtlError('这是观看模式，不能操作');
    return s;
  }

  static Future<Map<String, Object?>> _multiScreen(
    String device,
    CtlScreen s,
    Map<String, Object?> args,
  ) async {
    final multi = _streaming(s).ctlMultiScreen;
    if (multi == null) throw CtlError('当前会话不支持多屏布局');
    Map<String, Object?> snapshot() => {
      'available': multi.available,
      'desktop': multi.desktop,
      'mode': multi.mode.name,
      'pending': multi.pending,
      'split': multi.split,
      'epoch': multi.epoch,
      'unifiedDetachedWindows': multi.unifiedDetachedWindows,
      'streamTokens': {
        for (final entry in multi.streamTokens.entries)
          '${entry.key}': entry.value,
      },
      'tiles': [
        for (final tile in multi.tiles)
          {
            'id': tile.id,
            'slot': tile.slot,
            'x': tile.bounds.left.round(),
            'y': tile.bounds.top.round(),
            'width': tile.bounds.width.round(),
            'height': tile.bounds.height.round(),
          },
      ],
    };
    final rawMode = args['mode'];
    if (rawMode == null) return snapshot();
    final requested = switch (rawMode) {
      'single' => MultiScreenMode.single,
      'split' => MultiScreenMode.split,
      'merged' || 'merge' => MultiScreenMode.merged,
      _ => throw CtlError('无效的多屏模式：$rawMode'),
    };
    if (requested == MultiScreenMode.split && !multi.desktop) {
      throw CtlError('当前设备不支持多屏分窗');
    }
    if (requested != MultiScreenMode.single && !multi.available) {
      throw CtlError('当前会话多屏不可用');
    }
    if (multi.mode == requested && !multi.changing) return snapshot();
    final done = Completer<Map<String, Object?>>();
    late final StreamSubscription<(String, Map<String, Object?>)> sub;
    void check() {
      if (done.isCompleted) return;
      if (multi.mode == requested && !multi.changing) {
        done.complete(snapshot());
      } else if (requested != MultiScreenMode.single &&
          !multi.changing &&
          multi.mode == MultiScreenMode.single) {
        done.completeError(CtlError('多屏切换失败，已回退单屏'));
      }
    }
    sub = _events.stream.listen((r) {
      if (r.$1 != device || done.isCompleted) return;
      final e = r.$2;
      if (e['kind'] == 'ended' || e['kind'] == _closed) {
        done.completeError(CtlError('会话已结束'));
      } else if (e['kind'] == 'multiscreen-state') {
        final state = e['multiscreen'];
        if (state is Map &&
            state['error'] is String &&
            (state['error'] as String).isNotEmpty) {
          done.completeError(CtlError(state['error'] as String));
        }
      }
    });
    multi.addListener(check);
    try {
      multi.choose(requested);
      check();
      return await done.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw CtlError('等待多屏布局切换超时'),
      );
    } finally {
      multi.removeListener(check);
      await sub.cancel();
    }
  }

  static Future<Map<String, Object?>> _waitFor(String device, Set<String> kinds, Duration timeout) => _events.stream
      .where((r) => r.$1 == device && (kinds.contains(r.$2['kind']) || const {'ended', _closed}.contains(r.$2['kind'])))
      .map((r) => r.$2)
      .first
      .timeout(timeout, onTimeout: () => throw CtlError('等待被控端回应超时'))
      .then((e) => kinds.contains(e['kind']) ? e : throw CtlError('会话已结束'));

  static Map<String, Object?>? _size(Size? s) =>
      s == null ? null : {'width': s.width.round(), 'height': s.height.round()};

  static Map<String, Object?>? statsJson(RemoteStats? s) {
    if (s == null) return null;
    final latency = s.frameLatency;
    return {
      'since': s.since?.toIso8601String(),
      'rtt': s.rtt,
      'fps': s.fps,
      'kbps': s.kbps,
      'loss': s.loss,
      'route': s.route,
      'protocol': s.protocol,
      'localType': s.localType,
      'remoteType': s.remoteType,
      'address': s.address,
      'size': _size(s.size),
      'native': _size(s.native),
      'limit': _size(s.limit),
      if (s.streamModes != null) 'streamModes': writeStreamModes(s.streamModes),
      if (s.streamBlocks.isNotEmpty) 'streamBlocks': writeStreamBlocks(s.streamBlocks),
      'targetFps': s.targetFps,
      'bitrate': s.bitrate,
      'mode': s.mode,
      'pending': s.pending,
      'encoder': s.encoder,
      'capture': s.capture,
      'decoder': s.decoder,
      'frameMs': latency == null
          ? null
          : {
              'total': latency.total,
              'captureEstimated': false,
              'totalEstimated': latency.total != null && latency.estimated,
              'clockErrorMs': s.frameLatencyErrorMs,
              'frameSource': s.frameLatencySource,
              'incomplete': s.frameLatencySource == 'c',
              'captureSource': s.captureSource,
              'estimatedStages': ['send', 'network', 'decode', 'display'],
              for (final p in latency.parts) p.$1: p.$2,
            },
    };
  }
}
