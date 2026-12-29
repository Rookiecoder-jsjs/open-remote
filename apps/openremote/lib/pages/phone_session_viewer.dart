// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

// Native mobile display is on by default; pass OPENREMOTE_MOBILE_NATIVE_VIDEO=false to force fallback.
const _allowMobileNativeVideo = bool.fromEnvironment('OPENREMOTE_MOBILE_NATIVE_VIDEO', defaultValue: true);

/// Live viewer lifecycle, viewer events, cursor shape and video quality.
extension _SessionViewer on _PhoneSessionPageState {
  void _chooseMultiScreen(MultiScreenMode mode) {
    _releaseAllInput();
    _setState(() {
      _multiScreen.choose(mode);
      _zoom = 1;
      _pan = Offset.zero;
    });
  }

  // Live remote viewer lifecycle ---------------------------------------------

  Future<void> _startViewer() async {
    _statsTracker.cancelFrameStats();
    final t = _remote;
    if (t == null || !widget.connection.enabled) return;
    final switching = _recovery.active || _switchingToControl;
    _streamStalls.beginConnection(rebuilding: switching);
    _diagnostics?.mark('viewerStart');
    _qualityReady = false;
    _requestedStreamFormat = null;
    _qualityRetry?.cancel();
    _qualityRetry = null;
    _qualityResponseTimeout?.cancel();
    _qualityChange = null;
    _confirmedBitrate = null;
    _controlBitrate = null;
    _qualityRetries = 0;
    _setCursorShape(null);
    _displays.reset();
    _multiScreen.bind(null);
    _remoteWindows.bind(null);
    _streamStalls.setMainVideoPaused(false);
    _hostSupports = null;
    _hostNativeTouch = false;
    _securityPreferences.reset();
    _controlGranted = null;
    _keyboardFocus.unfocus();
    _clipboard?.close();
    _clipboard = null;
    _clearMicrophone();
    _nativeDisplayNotice.dismiss();
    _gamepad.resetLink();
    _setState(() {
      _phase = switching ? RemotePhase.switching : RemotePhase.connecting;
      _error = null;
      _assistProblem = null;
      _videoSize = null;
      _stats = const RemoteStats();
      _showHDR = false;
      _colorTextureId = null;
      _codecRequest = null;
      _trueColorHardware = null;
      _colorFeedback.value = null;
    });
    try {
      final softwareDecode = VideoChoice.supportsSoftwareDecode
          ? await VideoChoice.softwareDecode()
          : false;
      if (!mounted) return;
      if (_softwareDecode != softwareDecode) {
        _setState(() => _softwareDecode = softwareDecode);
      }
      unawaited(_decodeNotice.load().then((_) => _checkSoftwareDecode()));
      unawaited(_startupCodec.load().then((_) {
        if (mounted) _applyVideoQuality();
      }));
      final viewer = await ORRemoteViewer.start(
        server: t.currentServer,
        token: t.token,
        source: t.source,
        target: t.target,
        assistTarget: t.assistTarget,
        verifyCode: t.verifyCode,
        useFavoriteCode: t.useFavoriteCode,
        saveFavoriteCode: t.saveFavoriteCode,
        mode: t.mode,
        relayOnly: _relayOnly,
        observeStartup: _diagnostics != null,
        observeStreamHealth: true,
        allowNativeVideo: _allowMobileNativeVideo,
        recovering: _recovery.active,
        softwareDecode: softwareDecode,
      );
      if (!mounted || _phase == RemotePhase.failed) {
        unawaited(viewer.stop());
        return;
      }
      _diagnostics?.mark('viewerHandleReady');
      _systemAudioNotice.reset();
      _viewer = viewer;
      final output = _mobileVideo = _allowMobileNativeVideo && viewer.nativeVideo
          ? MobileVideoTarget(
              viewer.id,
              onReady: () {
                if (!mounted || _viewer != viewer) return;
                _nativeDisplayNotice.dismiss();
                if (_stats.displayMode != DisplayRenderMode.native) {
                  _setState(
                    () => _stats = _stats.copyWith(
                      displayMode: DisplayRenderMode.native,
                    ),
                  );
                }
              },
              onFallback: (why) => _streamStalls.event({
                'kind': 'native-display-unavailable',
                'why': why,
              }),
              onUnavailable: (_) {
                if (!mounted || _viewer != viewer) return;
                _onNativeDisplayFallback(viewer);
              },
            )
          : null;
      _multiScreen.bind(viewer);
      _remoteWindows.bind(viewer);
      _unlock.bind(viewer);
      _clipboard = SessionClipboard(
        viewer,
        active: () =>
            mounted &&
            _canControl &&
            !_displays.busy &&
            !_inPip &&
            _phase == RemotePhase.streaming &&
            (WidgetsBinding.instance.lifecycleState ??
                    AppLifecycleState.resumed) ==
                AppLifecycleState.resumed,
      )..setSyncEnabled(_m.syncClipboard);
      _syncMediaPause(force: true);
      unawaited(viewer.setSmooth(_m.smooth));
      _events = viewer.events.listen((event) {
        if (_viewer != viewer) return;
        if (output != null && event['generation'] != null) {
          output.receive(event);
        }
        _onViewerEvent(event);
      });
      final device = _remote?.target;
      if (device != null) SessionControl.attach(device, this);
      _setState(() {});
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (_recovery.active) {
        _recovery.detail = e.message ?? e.code;
        _hostReconnectTimer = Timer(_recovery.next(), () => unawaited(_retryViewer()));
        return;
      }
      _recovery.end();
      _switchingToControl = false;
      _switchingWaitingApproval = false;
      _diagnostics?.mark('viewerStartFailed');
      _launcher.handle(const {'kind': 'error'}, null);
      _setState(() {
        _phase = RemotePhase.failed;
        _error = e.message ?? '无法启动远控组件 (${e.code})';
      });
    } on MissingPluginException {
      if (!mounted) return;
      _recovery.end();
      _switchingToControl = false;
      _switchingWaitingApproval = false;
      _diagnostics?.mark('viewerStartFailed');
      _launcher.handle(const {'kind': 'error'}, null);
      _setState(() {
        _phase = RemotePhase.failed;
        _error = '当前平台暂不支持原生串流';
      });
    }
  }

  void _onNativeDisplayFallback(ORRemoteViewer viewer) {
    if (_stats.displayMode != DisplayRenderMode.compatibilityFallback) {
      _setState(
        () => _stats = _stats.copyWith(
          displayMode: DisplayRenderMode.compatibilityFallback,
        ),
      );
    }
    if (!_appForeground || _inPip) return;
    _nativeDisplayNotice.showFallback(
      context,
      onRetry: () => _retryNativeDisplay(viewer),
    );
  }

  void _retryNativeDisplay(ORRemoteViewer viewer) {
    if (!mounted || _viewer != viewer) return;
    _nativeDisplayNotice.dismiss();
    if (_mobileVideo?.id == viewer.id && _mobileVideo!.retry()) {
      _setState(() => _stats = _stats.copyWith(clearDisplayMode: true));
    }
  }

  Future<void> _retryViewer({bool keepSwitching = false}) async {
    if (_restartingViewer) return;
    _restartingViewer = true;
    _nativeDisplayNotice.dismiss();
    _hostReconnectTimer?.cancel();
    _hostReconnectTimer = null;
    if (_diagnostics != null) {
      _diagnostics = SessionDiagnostics()..mark('retry');
    }
    _launcher.reset();
    _releaseAllInput();
    unawaited(_events?.cancel());
    _events = null;
    _stopSessionMicrophone();
    final old = _viewer;
    final switching = _recovery.active || _switchingToControl || keepSwitching;
    final closing = switching && old != null && _videoSize != null
        ? _holdPicture(old)
        : old?.stop();
    _viewer = null;
    _unlock.bind(null);
    _clipboard?.close();
    _clipboard = null;
    _setState(() => _phase = switching ? RemotePhase.switching : RemotePhase.connecting);
    try {
      try {
        await closing;
      } on PlatformException {
        // A failed viewer may already have been removed by the native side.
      } on MissingPluginException {
        // Let startup report an unavailable plugin.
      }
      if (mounted && _phase != RemotePhase.failed) await _startViewer();
    } finally {
      _restartingViewer = false;
    }
  }

  bool get _inBackground => const {
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
  }.contains(WidgetsBinding.instance.lifecycleState);

  void _expireRecovery() {
    if (!mounted) return;
    _hostReconnectTimer?.cancel();
    _hostReconnectTimer = null;
    // Nobody is watching: reconnect on return instead of failing now.
    _resumeRejoin = _inBackground && _remote?.isAssist == false;
    unawaited(_events?.cancel());
    _events = null;
    if (_viewer case final viewer?) {
      // The frame waits in its texture however long the app stays away.
      unawaited(_resumeRejoin && _videoSize != null ? _holdPicture(viewer) : viewer.stop());
    }
    _viewer = null;
    _releaseRefreshRate();
    _clipboard?.close();
    if (_resumeRejoin) {
      _manualReconnect = true;
      _hostReconnectAttempt = null;
      _setState(() {
        _phase = RemotePhase.switching;
        _clearMicrophone();
      });
      return;
    }
    _setState(() {
      _phase = RemotePhase.failed;
      _error = _firstConnection
          ? _recovery.detail ?? ReconnectWindow.firstTimeout
          : ReconnectWindow.timeout;
      _clearMicrophone();
    });
  }

  bool _isAccountHostUnavailable(Map<String, Object?> event) {
    if (_manualReconnect &&
        (event['errorCode'] == 'account_host_busy' ||
            event['error'] == '该设备当前有传入会话')) {
      return false;
    }
    if (event['errorCode']
        case 'account_host_unavailable' || 'account_host_busy') {
      return true;
    }
    // A route switch also has to recover against older signaling servers.
    return event['errorCode'] == null &&
        const {'对方尚未开启同账号控制', '该设备当前有传入会话'}.contains(event['error']);
  }

  bool _retryAfterHostReconnect() {
    final attempt = _hostReconnectAttempt;
    if (attempt == null ||
        attempt >= _PhoneSessionPageState._hostReconnectDelays.length) {
      return false;
    }
    _hostReconnectAttempt = attempt + 1;
    _hostReconnectTimer = Timer(
      Duration(
        milliseconds: _manualReconnect
            ? const [500, 1000, 2000, 4000, 4000][attempt]
            : _PhoneSessionPageState._hostReconnectDelays[attempt],
      ),
      () => unawaited(_retryViewer()),
    );
    return true;
  }

  bool get _offerAutomaticRoute =>
      _relayOnly &&
      const {
        '服务器未配置可用的 TURN 中转',
        '信令服务器不支持指定安全中转',
        '没有找到可用的直连或中继路径',
      }.contains(_error);

  Future<void> _retryAssistCode(String problem) async {
    final remote = _remote;
    if (remote == null || _assistPromptOpen) return;
    _assistPromptOpen = true;
    _releaseAllInput();
    _syncMobileInputState();
    final result = await showAssistCodePrompt(
      context,
      deviceName: widget.deviceName,
      canSave: remote.fromFavorite,
      save: remote.useFavoriteCode || remote.saveFavoriteCode,
      problem: problem,
    );
    _assistPromptOpen = false;
    if (mounted) _syncMobileInputState();
    if (!mounted || result == null) return;
    final (code, save) = result;
    _remote = remote.withVerificationCode(code, save: save);
    await _retryViewer();
  }

  String _nextChangeId() => _changeIds.next();

  void _onViewerEvent(Map<String, Object?> e) {
    if (!mounted || _hostReconnectTimer != null || _resumeRejoin) return;
    if (_systemAudioNotice.receive(context, e['kind'], muted: _viewerMuted)) return;
    if (_awdlNotice.receive(e)) {
      _awdlNotice.show(context, overPicture: true);
      return;
    }
    _streamStalls.event(
      e,
      adjusting:
          _displays.busy ||
          _qualityChange != null ||
          _stats.pending ||
          _stats.codecPending,
    );
    final device = _remote?.target;
    if (device != null) SessionControl.event(device, e);
    if (_unlock.receive(_viewer, e)) return;
    _diagnostics?.event(e);
    if (SessionDiagnostics.enabled &&
        defaultTargetPlatform == TargetPlatform.android &&
        _diagnostics != null &&
        (e['kind'] == 'video-surface-first' ||
            e['kind'] == 'video-output-first' ||
            e['kind'] == 'host-startup')) {
      debugPrintSynchronously('ORConnect ${jsonEncode(_diagnostics!.startupTrace())}');
    }
    final clipboard = _clipboard;
    final clipboardWasAvailable = clipboard?.syncAvailable;
    clipboard?.onEvent(e);
    if (clipboard?.syncAvailable != clipboardWasAvailable) {
      _m.update(() {});
    }
    _launcher.handle(e, _viewer);
    _displays.handle(e);
    final previousMultiScreen = _multiScreen.merged?.epoch;
    if (_multiScreen.receive(e)) {
      if (previousMultiScreen != _multiScreen.merged?.epoch) {
        _releaseAllInput();
        _zoom = 1;
        _pan = Offset.zero;
      }
      final state = e['multiscreen'];
      if (e['error'] is String || state is Map && state['error'] is String) {
        _showError(S.of(context).multiScreenUnavailable);
      }
      _setState(() {});
      return;
    }
    final previousWindowSlot = _remoteWindows.activeMobileStream?.slot;
    final previousWindowEpoch = _remoteWindows.activeMobileStream?.epoch;
    if (_remoteWindows.receive(e)) {
      _streamStalls.setMainVideoPaused(_remoteWindows.mainPaused);
      final nextWin = _remoteWindows.activeMobileStream;
      if (nextWin?.slot != previousWindowSlot || nextWin?.epoch != previousWindowEpoch) {
        _releaseAllInput();
        _zoom = 1;
        _pan = Offset.zero;
      }
      if (e['kind'] == 'window-error' && e['error'] is String) {
        _showError(e['error'] as String);
      } else if (e['kind'] == 'window-closed') {
        final name = (e['appName'] as String?)?.isNotEmpty == true
            ? e['appName'] as String
            : ((e['title'] as String?) ?? '');
        if (name.isNotEmpty) {
          _showHint(S.of(context).windowClosedNotice(name));
        }
      }
      _setState(() {});
      return;
    }
    switch (e['kind']) {
      case 'state':
        switch (e['state']) {
          case 'waiting':
            _hostReconnectAttempt = null;
            if (_switchingToControl) {
              _setState(() => _switchingWaitingApproval = true);
            } else if (!_recovery.active) {
              _setState(() => _phase = RemotePhase.waiting);
            }
          case 'recovering':
            if (_micOn || _micChanging) unawaited(_setMicrophone(false));
            _recovery.begin(_expireRecovery, first: _firstConnection);
            _setState(() {
              _stats = resetStatsForRecovery(_statsTracker, _stats);
            });
            _releaseAllInput();
            _setState(() => _phase = _recovery.active ? RemotePhase.switching : RemotePhase.connecting);
            _syncMobileInputState();
          case 'connected':
            _displays.waitForList();
            if (_videoSize != null) {
              _recovery.end();
              _setState(() => _phase = RemotePhase.streaming);
              _syncMobileInputState();
              _syncCursorVisibility();
            } else if (_phase == RemotePhase.connecting) {
              _setState(() => _phase = RemotePhase.preparingVideo);
            }
        }
      case 'accepted':
        _hostReconnectAttempt = null;
        final grantedControl = e['mode'] == 'control';
        _controlGranted = grantedControl;
        final wasSwitching = _switchingToControl;
        if (wasSwitching) _switchingWaitingApproval = false;
        if (!grantedControl && _remote?.mode == 'control') {
          _controlRefusedByHost = true;
        } else if (grantedControl) {
          _controlRefusedByHost = false;
        }
        if (_videoSize == null) {
          _phase = (_recovery.active || _switchingToControl)
              ? RemotePhase.switching
              : RemotePhase.connecting;
        }
        _m.update(() {
          if (grantedControl && wasSwitching) {
            _m.viewOnly = false;
          } else if (!grantedControl) {
            _m.viewOnly = true;
          }
        });
        if (wasSwitching && !grantedControl) {
          _showHint(S.of(context).switchToControlViewOnly);
        }
        _syncMobileInputState();
        _syncCursorVisibility();
        _restoreSecurityPreferences();
      case 'video-size':
        _connectedOnce = true;
        if (!_receivedFirstFrame) {
          _receivedFirstFrame = true;
          widget.onFirstFrame?.call();
        }
        _recovery.end();
        _recovery.detail = null;
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _displays.waitForList();
        final (size, nextStats) = applyVideoSizeEvent(_stats, e);
        final firstFrame = _phase != RemotePhase.streaming;
        _setState(() {
          _videoSize = size;
          _phase = RemotePhase.streaming;
          _stats = nextStats;
        });
        _syncMobileInputState();
        if (firstFrame) _syncCursorVisibility();
      case 'cursor-state':
        _receiveCursorShape(e['cursor']);
      case 'picture-in-picture':
        final inPip = e['active'] == true;
        if (inPip) _releaseAllInput();
        _setState(() => _inPip = inPip);
        _streamStalls.check();
        _syncMobileInputState();
      case 'route':
        _statsTracker.applyRoute(e);
      case 'stream-options':
        _setState(() => _stats = _stats.applyStreamOptions(e));
        _applyVideoQuality();
      case 'video-adapted':
        showAdaptationNotice(context, e, fixedSize: _requestedStreamFormat?.fixedSize ?? false);
        _setState(() => _stats = applyQualityOrVideoEvent(_stats, e));
        _syncRefreshRate();
      case 'quality-ready':
      case 'video-applied':
        final ready = e['kind'] == 'quality-ready';
        if (ready) {
          final supported = e['nativeTouch'] == true;
          if (!supported && _nativeTouch.hasActive) {
            _nativeTouch.cancelAll();
          }
          _hostNativeTouch = supported;
        }
        _setState(() => _stats = applyQualityOrVideoEvent(_stats, e));
        if (ready) {
          _qualityReady = true;
          _applyVideoQuality();
        } else {
          _finishVideoQuality(e);
        }
        _syncRefreshRate();
      case 'mode-applied':
        _setState(() => _stats = applyModeAppliedEvent(_stats, e));
        _applyVideoQuality();
      case 'capture-state':
        _setState(() => _stats = applyCaptureStateEvent(_stats, e));
      case 'display-list':
      case 'display-confirmed':
      case 'display-error':
        _applyVideoQuality();
      case 'mode-error':
        _setState(() => _stats = _stats.copyWith(pending: false));
        _applyVideoQuality();
        _showError(S.of(context).reason(e['error'] as String?) ?? S.of(context).remoteFailed);
      case 'session-error':
        _showError(S.of(context).reason(e['error'] as String?) ?? S.of(context).remoteFailed);
      case 'video-error':
      case 'quality-error':
        if (e['id'] == _controlBitrate?.id) _controlBitrate = null;
        if (e['kind'] == 'video-error') {
          _setState(() => _stats = _stats.copyWith(pending: false));
        }
        if (!_finishVideoQuality(e)) {
          _showError(S.of(context).reason(e['error'] as String?) ?? S.of(context).remoteFailed);
        }
      case final String kind when kind.startsWith('gamepad-'):
        if (_gamepad.onRemoteEvent(e)) {
          _showHint(S.of(context).gamepadDriverMissingToast);
        }
      case 'microphone-unavailable':
        _m.update(_clearMicrophone);
      case 'microphone-available':
        _setState(() => _micAvailable = true);
        _m.update(() {});
      case 'microphone-setup':
        if (_micChanging) {
          _m.update(() {
            _micInstalling = true;
            _micDownloading = e['stage'] == 'download';
          });
        }
      case 'microphone-state':
      case 'microphone-error':
        final enabled = e['enabled'] == true;
        if (enabled && !_micChanging && !_micOn) return;
        _setState(() {
          _micChanging = _micInstalling = false;
          _micOn = enabled;
        });
        _m.update(() {});
        if (e['error'] case final String error) {
          _showError(S.of(context).microphoneError(error));
        }
      case 'quality-applied':
        final control = _controlBitrate;
        if (control != null && e['id'] == control.id) {
          _controlBitrate = null;
          _setState(() => _stats = _stats.copyWith(
            bitrate: () => control.request.confirmedLimit(e['bitrate']),
          ));
        } else {
          _finishVideoQuality(e);
        }
      case 'local-color-diagnostics':
        if (ColorDiagnostics.fromJson(e['colorDiagnostics']) case final diag?) {
          _setState(
            () => _stats = _stats.copyWith(viewerColorDiagnostics: diag),
          );
        }
      case 'color-track':
        _statsTracker.clearLocalStats();
        final hdr = e['codec'] == 'h265-hdr';
        final colorTexture = (e['textureId'] as num?)?.toInt();
        if (hdr || colorTexture != null) _nativeDisplayNotice.dismiss();
        _setState(() {
          _showHDR = hdr;
          _colorTextureId = colorTexture;
          if (hdr) {
            _stats = _stats.copyWith(displayMode: DisplayRenderMode.native);
          } else if (colorTexture != null) {
            _stats = _stats.copyWith(clearDisplayMode: true);
          } else if (_mobileVideo?.failed == true) {
            _stats = _stats.copyWith(
              displayMode: DisplayRenderMode.compatibilityFallback,
            );
          }
        });
      case 'codec-options':
        _setState(() {
          if (e['trueColorHardware'] case final bool supported) {
            _trueColorHardware = supported;
          }
          _stats = _stats.applyCodecEvent(e);
        });
        _checkSoftwareDecode();
        _applyVideoQuality();
      case 'codec-applied':
      case 'codec-error':
        final fallback = e['id'] == 'color-fallback';
        final request = _codecRequest;
        if (!fallback && request != null && e['id'] != request.id) break;
        final color = fallback ? _stats.codec : request?.color;
        _setState(() {
          _codecRequest = null;
          _stats = _stats
              .applyCodecEvent(e)
              .copyWith(clearLocalFrameStats: true);
        });
        final retrying = _startupCodec.retry(e, () {
          if (mounted) _applyVideoQuality();
        });
        if (e['kind'] == 'codec-error' && !retrying) {
          final s = S.of(context);
          if (color == 'h265-444' || color == 'h265-hdr') {
            final feature = ColorFeature.fromCodec(color!);
            final rawSwitchMessage = _colorSwitchError(s, color, e['error']);
            final attr = ColorAttribution.evaluate(
              feature: feature,
              negotiated: false,
              hdrActive: false,
              viewer: _stats.viewerColorDiagnostics,
              host: _stats.hostColorDiagnostics,
              runtimeError: rawSwitchMessage,
            );
            final message = e['error'] == '两端不支持此编码' &&
                    (_stats.viewerColorDiagnostics != null ||
                        _stats.hostColorDiagnostics != null)
                ? shortAttributionHint(attr, zh: s.isZh)
                : rawSwitchMessage;
            _colorFeedback.value = (color: color, message: message);
            _dismissHint = showColorUnavailableFeedback(
              context,
              attribution: attr,
              stats: _stats,
              usePage: true,
              overrideText: message,
              kind: SessionHintKind.error,
              onOpenDetails: () => unawaited(
                _openVideoCapabilitiesPage(
                  initialFocus: VideoCapability.fromCodec(color),
                  runtimeError: message,
                ),
              ),
            );
          } else if (color != null) {
            final message = _colorSwitchError(s, color, e['error']);
            _colorFeedback.value = (color: color, message: message);
            _dismissHint = showVideoCodecErrorFeedback(
              context,
              message: message,
              stats: _stats,
              usePage: true,
              onOpenDetails: () => unawaited(
                _openVideoCapabilitiesPage(runtimeError: message),
              ),
            );
          } else {
            _dismissHint = showVideoCodecErrorFeedback(
              context,
              message: s.videoCodecError,
              stats: _stats,
              usePage: true,
              onOpenDetails: () => unawaited(
                _openVideoCapabilitiesPage(runtimeError: s.videoCodecError),
              ),
            );
          }
        }
        _checkSoftwareDecode();
        _applyVideoQuality();
      case 'decoder':
        _setState(
          () => _stats = _stats.copyWith(decoder: e['decoder'] as String?),
        );
        _checkSoftwareDecode();
      case 'decode-failed':
        // Decoding stops in the background and restarts on return.
        if (_appForeground) _decodeNotice.failed(context, _stats, _useH264);
      case 'frame-stats':
        _statsTracker.applyHostFrameStats(e, displaysBusy: _displays.busy);
      case 'local-frame-stats':
        _statsTracker.applyLocalFrameStats(e, displaysBusy: _displays.busy);
      case 'session-state':
        final st = e['session'];
        if (st is Map) {
          final sup = st['supports'];
          _hostSupports = sup is List ? sup.whereType<String>().toSet() : {};
          _hostVirtualDisplay = st['virtualDisplay'] == true;
          _applySecurity((
            privacy: st['privacy'] as String? ?? 'off',
            lockOnEnd: st['lockOnEnd'] == true,
            muted: st['muted'] == true,
            restoreSound: st['restoreSound'] != false,
          ));
          _restoreSecurityPreferences();
        }
      case 'error':
        _decodeNotice.dismiss();
        _nativeDisplayNotice.dismiss();
        _stopSessionMicrophone();
        if (_remote?.isAssist == false && _recovery.retry(e, background: _inBackground) &&
            (_manualReconnect || _recovery.active || e['errorCode'] != 'account_host_unavailable' || _hostReconnectAttempt == null)) {
          _releaseAllInput();
          _recovery.begin(_expireRecovery, first: _firstConnection);
          _recovery.detail = e['error'] as String?;
          _manualReconnect = true;
          _hostReconnectAttempt = null;
          _setState(() => _phase = RemotePhase.switching);
          if (_inBackground) {
            _resumeRejoin = true;
          } else {
            _hostReconnectTimer = Timer(_recovery.next(immediate: e['errorCode'] == 'session_rejoin'), () => unawaited(_retryViewer()));
          }
          return;
        }
        _recovery.end();
        _recovery.detail = null;
        final hostUnavailable =
            _hostReconnectAttempt != null && _isAccountHostUnavailable(e);
        if (hostUnavailable && _retryAfterHostReconnect()) return;
        final wasSwitching = _switchingToControl;
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _hostReconnectAttempt = null;
        _releaseAllInput();
        _releaseRefreshRate();
        _clipboard?.close();
        // The native side may still hold the last frame for a retry.
        unawaited(_viewer?.stop());
        final problem = _remote?.isAssist == true
            ? assistCodeError(context, e)
            : null;
        final rawError = e['error'] as String?;
        final switchError =
            wasSwitching && rawError == '被控端拒绝连接或确认超时'
            ? S.of(context).switchToControlDenied
            : null;
        _setState(() {
          _phase = RemotePhase.failed;
          _error = hostUnavailable
              ? S.of(context).routeHostUnavailable
              : problem ?? switchError ?? rawError ?? '连接失败';
          _assistProblem = problem;
        });
        _syncMobileInputState();
        if (problem != null) unawaited(_retryAssistCode(problem));
      case 'ended':
        _decodeNotice.dismiss();
        _nativeDisplayNotice.dismiss();
        _recovery.end();
        _switchingToControl = false;
        _switchingWaitingApproval = false;
        _awdlNotice.close();
        _multiScreen.bind(null);
        _hostNativeTouch = false;
        _releaseAllInput();
        _setCursorShape(null);
        _releaseRefreshRate();
        _setState(() {
          if (_phase != RemotePhase.failed) _phase = RemotePhase.ended;
          _stopSessionMicrophone();
        });
        _syncMobileInputState();
    }
    restoreDisplaysIfReady(
      _displays,
      e,
      ready:
          _canControl &&
          _phase == RemotePhase.streaming &&
          !_stats.pending && !_stats.codecPending &&
          _qualityChange == null &&
          _qualityRetry == null,
    );
  }

  void _syncCursorVisibility() {
    final local = _usesLocalCursor;
    if (!local) _setCursorShape(null);
    _viewer?.streamRemoteCursor(local);
    if (_controlGranted == true) _viewer?.showRemoteCursor(!local);
  }

  void _setCursorShape(_CursorShape? shape) {
    if (_m._cursorShape != shape) _m.update(() => _m._cursorShape = shape);
  }

  void _receiveCursorShape(Object? payload) {
    if (!_usesLocalCursor ||
        payload is! Map ||
        payload['available'] != true) {
      return;
    }

    final image = payload['png'];
    final width = payload['width'], height = payload['height'];
    final hotX = payload['hotX'], hotY = payload['hotY'];
    if (image is! String ||
        image.length > 7400 ||
        width is! num ||
        height is! num ||
        hotX is! num ||
        hotY is! num ||
        width <= 0 ||
        height <= 0) {
      return;
    }
    final size = Size(width.toDouble(), height.toDouble());
    final hotspot = Offset(hotX.toDouble(), hotY.toDouble());
    final previous = _m._cursorShape;
    if (previous != null &&
        previous.encoded == image &&
        previous.size == size &&
        previous.hotspot == hotspot) {
      return;
    }
    try {
      final bytes = previous != null && previous.encoded == image
          ? previous.bytes
          : base64Decode(image);
      _setCursorShape(_CursorShape(image, bytes, size, hotspot));
    } on FormatException {
      // Keep the current local cursor if the host image could not be decoded.
    }
  }

  String _trueColorUnavailable(S s) {
    if (_trueColorHardware == false) return s.androidTrueColorUnavailable;
    return _remoteIsMac
        ? s.macHostTrueColorUnavailable
        : s.trueColorUnavailable;
  }

  String _colorSwitchError(S s, String color, Object? error) => switch (error) {
    '两端不支持此编码' =>
      color == 'h265-444' ? _trueColorUnavailable(s) : s.hdrUnavailable,
    '视频设置不可用或另一项切换正在进行' => s.videoColorBusy,
    '编码器切换超时' => s.videoColorSwitchTimeout,
    '无法发送编码切换请求' => s.videoColorSendError,
    '主控端无法继续显示此色彩模式' => s.videoColorOutputError,
    _ => s.videoColorError,
  };

  void _useH264() {
    if (mounted) _setVideoCodec('h264');
  }

  void _checkSoftwareDecode() {
    if (mounted) _decodeNotice.softwareH265(context, _stats, _useH264);
  }

  Future<void> _openVideoCapabilitiesPage({
    VideoCapability? initialFocus,
    String? runtimeError,
  }) => _runPortraitSubpage(
    () => openVideoCapabilitiesPage(
      context,
      data: VideoCapabilitiesViewData.fromStats(
        _stats,
        initialFocus: initialFocus,
        runtimeError: runtimeError,
      ),
    ),
  );

  void _setVideoCodec(String preference, {String? feedbackColor}) {
    final viewer = _viewer;
    if (viewer == null || _stats.codecPending) return;
    final color =
        feedbackColor ??
        switch (preference) {
          'normal' || 'h265-444' || 'h265-hdr' => preference,
          _ when _stats.usesColorStream => 'normal',
          _ => null,
        };
    if (!_stats.canSelectCodec(preference) ||
        _qualityChange != null ||
        (color != null && _displays.busy)) {
      if (color != null) {
        final message = S.of(context).videoColorBusy;
        _colorFeedback.value = (color: color, message: message);
        _showHint(message);
      }
      return;
    }
    if (isVideoChoice(preference)) {
      unawaited(VideoChoice.saveSessionCodec(preference));
    }
    _startupCodec.cancel();
    _decodeNotice.dismiss();
    _releaseAllInput();
    final id = _nextChangeId();
    _codecRequest = (id: id, color: color);
    _colorFeedback.value = null;
    _setState(() => _stats = _stats.copyWith(codecPending: true));
    _streamStalls.settingsChanged();
    viewer.setVideoCodec(id, preference);
  }

  void _setSoftwareDecode(bool on) {
    if (!mounted || !VideoChoice.supportsSoftwareDecode || _softwareDecode == on) {
      return;
    }
    _setState(() => _softwareDecode = on);
    unawaited(VideoChoice.setSoftwareDecode(on));
    if (!_live || _phase != RemotePhase.streaming) return;
    if (_remote?.isAssist == true) {
      final zh = S.of(context).isZh;
      showSessionHint(
        context,
        zh ? '已保存解码方式，下次连接生效' : 'Decoding mode saved; applies on next connection',
      );
      return;
    }
    _decodeNotice.dismiss();
    _nativeDisplayNotice.dismiss();
    _recovery.end();
    _recovery.detail = null;
    unawaited(_retryViewer(keepSwitching: true));
  }

  void _applyVideoQuality() {
    final viewer = _viewer;
    if (viewer == null ||
        !_qualityReady ||
        _displays.busy ||
        _stats.pending ||
        _stats.codecPending ||
        _qualityChange != null ||
        _qualityRetry != null) {
      return;
    }
    final format = preferredStreamFormat(
      saved: _m.streamLimit,
      screen: _displays.desktopSize(_stats),
      extendedSizes: _stats.extendedSizes,
      modes: _stats.streamModes,
      fps: streamDisplayFrameRate(_preferredFrameRate, _displays.refreshMilliHz),
    );
    var changeFormat = _stats.formatReady && format != _requestedStreamFormat;
    if (changeFormat && _requestedStreamFormat == null && !format.fixedSize &&
        format.limit == _stats.limit && format.fps == _stats.targetFps) {
      _requestedStreamFormat = format;
      changeFormat = false;
    }
    // Keep automatic distinct from a custom cap equal to its numeric fallback.
    final request = SessionBitrateRequest(_m.bitrateBps, _stats.maxBitrate);
    final changeBitrate = _confirmedBitrate != request.limit;
    if (changeFormat && format.fixedSize && experimentalStreamSize(format.limit) && changeBitrate) {
      changeFormat = false;
    }
    if (!changeFormat) {
      if (_startupCodec.take(_stats) case final String codec) {
        final id = _nextChangeId();
        _startupCodec.sent(id);
        _codecRequest = (id: id, color: null);
        _setState(() => _stats = _stats.copyWith(codecPending: true));
        _streamStalls.settingsChanged();
        viewer.setVideoCodec(id, codec);
        return;
      }
    }
    if (!changeFormat && !changeBitrate) {
      return;
    }

    final id = _nextChangeId();
    _streamStalls.settingsChanged();
    _qualityChange = (
      id: id,
      revision: _qualityRevision,
      bitrate: changeFormat ? null : request,
      format: changeFormat ? format : null,
    );
    _qualityResponseTimeout = Timer(
      Duration(seconds: changeFormat ? 32 : 12),
      () {
        if (!mounted || _qualityChange?.id != id) return;
        _qualityChange = null;
        _showError(S.of(context).videoQualityTimeout);
      },
    );
    // The host applies only one encoder change at a time. Read the latest
    // selection again after each acknowledgement before sending another step.
    if (changeFormat) {
      _diagnostics?.requestVideoFormat();
      viewer.setVideoFormat(id, format.limit.width.toInt(), format.limit.height.toInt(),
        format.fps, fixedSize: format.fixedSize);
    } else {
      _controlBitrate = null;
      viewer.setBitrate(id, request.bps, automatic: request.automatic);
    }
  }

  /// Asks the window for the display mode that matches the stream's frame
  /// rate (the plugin picks the highest mode ≤ it). Without this ColorOS keeps
  /// a full-screen video window at 60 Hz.
  void _syncRefreshRate() {
    final fps = _stats.targetFps;
    if (fps == null || fps <= 0 || fps == _requestedRefreshRate) return;
    _requestedRefreshRate = fps;
    unawaited(
      OpenRemoteNative.preferRefreshRate(fps).then((applied) {
        if (!mounted || _requestedRefreshRate != fps) return;
        _streamStalls.event({
          'kind': 'refresh-rate-request',
          'requestedHz': fps,
          if (applied > 0) 'displayHz': applied.round(),
        });
      }),
    );
  }

  /// The session is over: the window goes back to the system's choice.
  void _releaseRefreshRate() {
    if (_requestedRefreshRate == 0) return;
    _requestedRefreshRate = 0;
    _streamStalls.event(const {
      'kind': 'refresh-rate-request',
      'requestedHz': 0,
    });
    unawaited(OpenRemoteNative.preferRefreshRate(0));
  }

  bool _finishVideoQuality(Map<String, Object?> event) {
    final change = _qualityChange;
    if (change == null || event['id'] != change.id) return false;
    _qualityResponseTimeout?.cancel();
    _qualityChange = null;
    final failed =
        event['kind'] == 'video-error' || event['kind'] == 'quality-error';
    final error = event['error'] as String?;
    if (failed &&
        event['fatal'] != true &&
        _qualityRetries < 16 &&
        isRetryableBusyEvent(event)) {
      _qualityRetries++;
      _qualityRetry = Timer(const Duration(milliseconds: 500), () {
        _qualityRetry = null;
        if (mounted) _applyVideoQuality();
      });
      return true;
    }
    _qualityRetries = 0;
    if (failed &&
        (change.revision == _qualityRevision || event['fatal'] == true)) {
      _showError(error ?? S.of(context).remoteFailed);
      return true;
    }
    if (!failed) {
      if (change.format != null) _requestedStreamFormat = change.format;
      if (change.bitrate case final request?) {
        _confirmedBitrate = request.confirmedLimit(event['bitrate']);
        // A host may confirm a smaller limit. Never overwrite a newer edit.
        final sameSelection = _m.bitrateBps == request.selected;
        if (sameSelection) {
          _setState(() => _stats = _stats.copyWith(bitrate: () => _confirmedBitrate));
          if (!request.automatic && change.revision == _qualityRevision &&
              _confirmedBitrate != _m.bitrateBps) {
            _m.updateOptions(() => _m.bitrateBps = _confirmedBitrate);
          }
        }
      }
    }
    _applyVideoQuality();
    return true;
  }

  void _sendHostSession() {
    final viewer = _viewer;
    if (viewer == null || !_canConfigureSecurity) return;
    viewer.setSession(
      _nextChangeId(),
      privacy: _m.privacyMode,
      lockOnEnd: _m.lockOnEnd,
      muted: _m.muteRemote,
      restoreSound: _m.restoreSound,
      virtualDisplay: _hostVirtualDisplay,
    );
  }
}
