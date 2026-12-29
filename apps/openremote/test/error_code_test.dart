// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_app/pages/session/reconnect.dart';
import 'package:openremote_app/pages/session/remote_stats_tracker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('host failures use readable messages on the session cover', () {
    for (final (raw, shown) in const [
      ('No interactive desktop is available', '被控端没有可用的桌面，请先在电脑上登录'),
      ('DuplicateOutput 0x80070005', '被控端无法采集屏幕画面'),
      ('无法启动兼容的视频编码器：x', '被控端无法启动视频编码器'),
      ('something odd', '被控端出错，连接已断开'),
      ('显示器被拔掉', '被控端出错：显示器被拔掉'),
    ]) {
      expect(connectionMessage('被控端出错：$raw'), shown);
    }
    expect(connectionMessage('对方已结束远程控制'), '对方已结束远程控制');
  });

  test('a refusing server is named and only retried while reconnecting', () {
    expect(connectionMessage('服务器连接数已满，请稍后再试'), '服务器连接数已满，请稍后再试');
    expect(connectionMessage('无法连接服务器：服务器暂时不可用，请稍后再试（HTTP 502）'), '服务器暂时不可用，请稍后再试');
    final window = ReconnectWindow();
    for (final code in const ['server_full', 'server_unavailable']) {
      expect(window.retry({'errorCode': code, 'error': 'x'}), isFalse);
    }
    window.begin(() {});
    addTearDown(window.end);
    for (final code in const ['server_full', 'server_unavailable']) {
      expect(window.retry({'errorCode': code, 'error': 'x'}), isTrue);
    }
  });

  test('a server without relay is named and only retried while reconnecting', () {
    expect(connectionMessage('服务器未配置可用的 TURN 中转'), '服务器没有开启中转，请关闭“优先使用中转线路”后重试');
    const direct = '无法建立直连，且服务器没有开启中转。请换个网络，或让两台设备连到同一个局域网后重试';
    expect(connectionMessage(direct), direct);
    final window = ReconnectWindow();
    const event = {'errorCode': 'relay_disabled', 'error': direct};
    expect(window.retry(event), isFalse);
    window.begin(() {});
    addTearDown(window.end);
    expect(window.retry(event), isTrue);
  });

  test('LAN failures are final at first and retried while reconnecting', () {
    const codes = ['lan_unreachable', 'lan_no_answer', 'incoming_session'];
    final window = ReconnectWindow();
    for (final code in [...codes, 'declined']) {
      expect(window.retry({'errorCode': code, 'error': 'x'}), isFalse);
    }
    window.begin(() {});
    addTearDown(window.end);
    for (final code in codes) {
      expect(window.retry({'errorCode': code, 'error': 'x'}), isTrue);
    }
    expect(window.retry({'errorCode': 'declined', 'error': 'x'}), isFalse);
  });

  test('a failure says what happened, then why', () {
    final s = S.ofSystem;
    ({String title, String? reason}) failure(String? error, {bool connected = false, bool ended = false}) =>
        connectionFailure(s, device: 'PC', connected: connected, ended: ended, error: error);
    expect(failure('设备不存在或已离线').title, s.cannotConnectTo('PC'));
    expect(failure('设备不存在或已离线').reason, s.reason('设备不在线，请确认它已开机并打开 OpenRemote'));
    expect(failure('连接失败'), (title: s.cannotConnectTo('PC'), reason: null));
    expect(failure(ReconnectWindow.timeout, connected: true).title, s.connectionLost);
    expect(failure(null, connected: true, ended: true), (title: s.remoteEnded, reason: null));
    expect(signInExpired('无法连接服务器：账号登录已失效'), isTrue);
    expect(signInExpired(null), isFalse);
  });

  test('an end with a reason is never retried', () {
    final window = ReconnectWindow()..begin(() {});
    addTearDown(window.end);
    for (final code in const ['host_closed', 'host_failed', 'taken_over', 'admin_ended']) {
      expect(window.retry({'errorCode': code, 'error': 'x'}), isFalse);
    }
  });

  test('ReconnectWindow.transient uses structured errorCode regardless of text', () {
    for (final code in const [
      'session_rejoin',
      'network_unavailable',
      'account_host_unavailable',
      'session_timeout',
      'no_ice_path',
      'signal_disconnected',
    ]) {
      expect(
        ReconnectWindow.transient({'errorCode': code, 'error': 'any text'}),
        isTrue,
        reason: 'expected $code to be transient',
      );
    }
    expect(
      ReconnectWindow.transient({
        'errorCode': 'device_offline',
        'error': '连接已结束或等待超时',
      }),
      isFalse,
    );
  });

  test('ReconnectWindow.retry handles device_offline errorCode when active', () {
    final window = ReconnectWindow();
    expect(window.retry({'errorCode': 'device_offline', 'error': 'offline'}), isFalse);
    window.begin(() {});
    addTearDown(window.end);
    expect(window.retry({'errorCode': 'device_offline', 'error': 'offline'}), isTrue);
    expect(window.retry({'errorCode': 'other_error', 'error': '设备不存在或已离线'}), isFalse);
  });

  test('isRetryableBusyEvent prefers quality_busy errorCode with legacy fallback', () {
    expect(
      isRetryableBusyEvent({'errorCode': 'quality_busy', 'error': 'localized text'}),
      isTrue,
    );
    expect(
      isRetryableBusyEvent({'errorCode': 'other', 'error': '上一项调整尚未完成'}),
      isFalse,
    );
    expect(
      isRetryableBusyEvent({'error': '上一项调整尚未完成'}),
      isTrue,
    );
  });
}
