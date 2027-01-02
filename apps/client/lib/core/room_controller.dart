import 'dart:async';
import 'device_audio_coordinator.dart';
import 'call_reconnect_coordinator.dart';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../platform/platform_bridge.dart';
import '../platform/windows_audio.dart';
import '../platform/playback_suppression.dart';
import 'api_client.dart';
import 'channel_sounds.dart';
import 'diagnostics.dart';
import 'livekit_adapter.dart';
import 'local_voice_activity.dart';
import 'member_latency.dart';
import 'listening_levels.dart';
import 'mic_policy.dart';
import 'microphone_flow.dart';
import 'models.dart';
import 'profile_store.dart';
import 'screen_share.dart';

/// 托梦语音房间与会话核心控制器。
///
/// 职责：
/// - 管理 profile 持久化配置、建房/进房/续期/断网重连、房主管控；
/// - 协调真实 LiveKit 通话与 `PlatformBridge` 后台保活/权限/设备/全局 PTT/托盘；
/// - 严格通过 [VoiceAudioPolicy] 保障“手动静音最高优先级”铁律；
/// - 维护内存态临时房间聊天（最多 100 条，绝不落盘）与成员状态同步。
class VoiceRoomController extends ChangeNotifier {
  VoiceRoomController({
    required PlatformBridge platformBridge,
    required ProfileStore profileStore,
    required TuoMengApiClient apiClient,
    required LiveKitAdapter liveKitAdapter,
    ChannelSounds? channelSounds,
    Uuid? uuid,
  }) : _bridge = platformBridge,
       _profileStore = profileStore,
       _api = apiClient,
       _liveKit = liveKitAdapter,
       _channelSounds = channelSounds ?? ChannelSounds(),
       _uuid = uuid ?? const Uuid();

  final PlatformBridge _bridge;
  final ProfileStore _profileStore;
  final TuoMengApiClient _api;
  final LiveKitAdapter _liveKit;
  final ChannelSounds _channelSounds;
  final Uuid _uuid;

  final VoiceAudioPolicy _policy = VoiceAudioPolicy();

  UserProfileSettings _settings = const UserProfileSettings(
    clientId: 'initializing',
  );
  bool _initialized = false;
  bool _busy = false;
  int _admission = 0;
  String? _statusMessage;
  String? _errorMessage;
  String? _microphoneError;
  int _micRevision = 0;
  bool _micRunning = false;
  bool _pttDown = false;
  final _playback = WindowsPlaybackSuppression();
  ValueListenable<PlaybackReport> get playbackReport => _playback;

  bool _background = false;
  bool _androidMediaInterrupted = false;
  bool _playingOtherMedia = false;
  final microphoneLevel = ValueNotifier<double>(0);
  late final _activity = LocalVoiceActivity(
    sensitivity: () => _settings.voiceSensitivity,
    onLevel: (value) {
      if (!_disposed) {
        microphoneLevel.value = _liveInput ? value.clamp(0, 1).toDouble() : 0;
      }
    },
    windows: _bridge.platformName == 'windows',
    readSender: () => _liveKit is RealLiveKitAdapter
        ? _liveKit.localMicrophoneLevel()
        : Future.value(),
    onChanged: _safeNotify,
  );

  bool get _liveInput =>
      _readyForAudioFeedback &&
      !_openingMedia &&
      _micRunning &&
      isMicActivelyPublishing &&
      (inputMode != VoiceInputMode.ptt || _pttDown) &&
      (_liveKit is! RealLiveKitAdapter || _liveKit.isMicrophoneLive);

  bool get _localSpeaking =>
      _liveInput &&
      (_activity.speaking ?? _activeSpeakers.contains(_session?.participantId));

  void _syncMicFeedback() {
    final live = _liveInput;
    if (!live && !_disposed) microphoneLevel.value = 0;
    if (!live) _activeSpeakers.remove(_session?.participantId);
    _activity.request(live && !_background && _liveKit is RealLiveKitAdapter);
    if (_bridge.platformName == 'windows') {
      // Follow the endpoint WebRTC actually selected, including any fallback
      // after a pinned speaker disconnects. Do not guess from the saved ID.
      _playback.request(
        _settings.playbackSuppressionEnabled &&
            (live ||
                (_readyForAudioFeedback &&
                    _micRunning &&
                    isMicActivelyPublishing &&
                    _policy.pttTransmitting &&
                    (_pttReleaseTimer?.isActive ?? false))),
        outputDeviceId: _devices.output,
        mode: _settings.playbackMode,
      );
    }
  }

  void _stopMicFeedback() {
    _micRunning = false;
    _pttDown = false;
    _activity.request(false);
    if (!_disposed) microphoneLevel.value = 0;
    _activeSpeakers.remove(_session?.participantId);
    _playback.request(false);
  }

  Future<String?> setEnhancedNoiseSuppression(bool enabled) =>
      _setWindowsProcessor(enabled, legacy: false);

  Future<String?> setLegacyEcho(bool enabled) =>
      _setWindowsProcessor(enabled, legacy: true);

  Future<String?> _setWindowsProcessor(
    bool enabled, {
    required bool legacy,
  }) async {
    if (_disposed || _bridge.platformName != 'windows') return null;
    final switched = legacy
        ? await requestLegacyEcho(enabled)
        : await requestEnhancedNoiseSuppression(enabled);
    if (!switched) {
      return '未能切换声音处理，请检查是否已更新到最新版。';
    }
    if (_disposed) return null;
    _settings = legacy
        ? _settings.copyWith(legacyEcho: enabled)
        : _settings.copyWith(enhancedNoiseSuppression: enabled);
    _safeNotify();
    try {
      await _profileStore.save(_settings);
      return null;
    } catch (_) {
      return '本次切换已生效，但未能保存到本机。';
    }
  }

  Future<void> setPlaybackSuppression(
    bool enabled, {
    PlaybackMode? mode,
  }) async {
    if (_disposed || _bridge.platformName != 'windows') return;
    final device = _devices.output ?? _settings.selectedOutputDeviceId;
    _settings = _settings.copyWith(
      playbackSuppressionEnabled: enabled,
      speakerModes: device == null || mode == null
          ? null
          : {..._settings.speakerModes, device: mode},
      playbackMode: mode,
    );
    _syncMicFeedback();
    _safeNotify();
    try {
      await _profileStore.save(_settings);
    } catch (_) {
      _statusMessage = '外放串音抑制的选择未能保存。';
      _safeNotify();
    }
  }

  ServerHealth? _lastHealth;
  MicPermissionState _micPermission = MicPermissionState.denied;
  int? _routeRequest;
  bool get switchingOutput => _routeRequest == _audioSession;
  String? _microphoneGainError;
  String? _voiceQualityError;
  Future<void>? _qualityQueue;
  Timer? _gainSave;
  int _gainRevision = 0;
  int _audioSession = 0;

  WindowsAudioControls? get _windowsAudio => switch (_bridge) {
    WindowsAudioControls controls => controls,
    _ => null,
  };
  String? get microphoneGainError => _microphoneGainError;
  String? get voiceQualityError => _voiceQualityError;
  int get callGeneration => _audioSession;
  bool _voiceReplaced = false;
  bool get voiceReplaced => _voiceReplaced;
  bool _firstVoiceNotice = false;
  void confirmFirstVoice() {
    if (isSpaceCall && _connectionPhase == RoomConnectionPhase.connected) {
      _firstVoiceNotice = false;
    }
  }

  String? get audioDeviceWarning => _devices.warning;
  String? get _inputId =>
      _windowsAudio == null ? _settings.selectedInputDeviceId : _devices.input;
  String? get _outputId => _windowsAudio == null
      ? _settings.selectedOutputDeviceId
      : _devices.output;

  RoomSessionData? _session;
  RoomServerSnapshot? _serverSnapshot;
  RoomConnectionPhase _connectionPhase = RoomConnectionPhase.idle;
  NetworkMetricsSnapshot _networkMetrics = const NetworkMetricsSnapshot();
  late final _memberLatency = MemberLatency(
    onChanged: _safeNotify,
    publish: (bytes) => _liveKit.publishData(
      topic: MemberLatency.topic,
      payload: bytes,
      reliable: false,
    ),
  );

  final Set<String> _activeSpeakers = <String>{};
  final Map<String, LiveKitRemoteParticipantSnapshot> _liveKitRemotes =
      <String, LiveKitRemoteParticipantSnapshot>{};
  // An empty LiveKit roster means everyone left. Distinguish it from the
  // first roster not having arrived for this particular call yet.
  int? _remoteRosterSession;
  final Map<String, MemberStateSyncPayload> _remotePeerStates =
      <String, MemberStateSyncPayload>{};
  final _levels = ListeningLevels();
  Map<String, double> get _memberVolumes => _levels.current;
  bool get _listeningOnly =>
      _bridge.platformName == 'android' &&
      _micPermission != MicPermissionState.granted &&
      _micPermission != MicPermissionState.unsupported;
  static const _permissionNotice = '正在旁听。点开麦允许使用麦克风后才能说话。';
  final List<ChatMessage> _chatMessages = <ChatMessage>[];

  Timer? _pttReleaseTimer;
  int _resumeChecks = 0;
  bool _missingVoice = false;
  int _disconnectRevision = 0;
  final _recovery = CallReconnectCoordinator();
  final _devices = DeviceAudioCoordinator();
  bool get _reconnectingSession => _recovery.recovering;
  Future<void>? _leaving;
  int? _recoveringMic;
  Stopwatch? _micRepairWindow;
  int _micRepairs = 0;
  MicFlowIssue? _waitingForSender;
  bool _openingMedia = false;
  int _snapshotRequest = 0;
  bool _disposed = false;

  bool _currentCall(int generation) =>
      !_disposed && isInRoom && generation == _audioSession;

  final List<StreamSubscription<dynamic>> _subscriptions =
      <StreamSubscription<dynamic>>[];

  PlatformBridge get bridge => _bridge;
  TuoMengApiClient get api => _api;
  bool _spaceCall = false;
  String? _spaceInviteCode;
  String? get spaceInviteCode => _spaceCall ? _spaceInviteCode : null;
  bool get isSpaceCall => _spaceCall;
  UserProfileSettings get settings => _settings;
  ScreenShareController? get screenShare =>
      _liveKit is RealLiveKitAdapter ? _liveKit.screenShare : null;
  bool get initialized => _initialized;
  bool _localTest = false;
  bool get isBusy => _busy || _localTest || _leaving != null;

  // Acquire before opening the dialog. Admission, tray joins and invite links
  // must not start a call while a local recording or replay is in progress.
  bool beginLocalTest() {
    if (_disposed ||
        isBusy ||
        isInRoom ||
        _leaving != null ||
        _bridge.platformName != 'windows') {
      return false;
    }
    _localTest = true;
    _safeNotify();
    return true;
  }

  void endLocalTest() {
    _localTest = false;
    _safeNotify();
  }

  String? get statusMessage => _statusMessage;
  String? get errorMessage => _errorMessage ?? _microphoneError;
  String? get microphoneError => _microphoneError;
  ServerHealth? get lastHealth => _lastHealth;
  MicPermissionState get micPermission => _micPermission;
  List<PlatformAudioDevice> get audioDevices => _devices.available;
  AudioOutputRoute get currentOutputRoute => _devices.route;

  RoomSessionData? get session => _session;
  RoomServerSnapshot? get serverSnapshot => _serverSnapshot;
  int get mediaParticipantCount => 1 + _liveKitRemotes.length;
  bool get isCapturingAudio => _liveInput;
  RoomConnectionPhase get connectionPhase => _connectionPhase;
  NetworkMetricsSnapshot get networkMetrics {
    // Don't leave the call status showing a frozen RTT after the badge expires.
    if (_networkMetrics.rttMs != null &&
        _memberLatency.read(_session?.participantId ?? '') == null) {
      return const NetworkMetricsSnapshot();
    }
    return _networkMetrics;
  }

  bool get isInRoom => _session != null;
  bool get isInActiveCall =>
      _session != null && _connectionPhase != RoomConnectionPhase.idle;
  bool get isHost => _session?.isHost == true;
  bool get isRoomLocked =>
      _serverSnapshot?.isLocked ?? _session?.isLocked ?? false;
  bool get isInviteActive =>
      _serverSnapshot?.inviteActive ?? (_session?.inviteCode != null);

  bool get isManualMuted => _policy.manualMuted;
  bool get isDeafened => _policy.deafened;
  bool get channelSoundsEnabled => _settings.channelSoundsEnabled;
  bool get _canPlayChannelSounds =>
      !_disposed && channelSoundsEnabled && !_policy.shouldSilenceRemoteAudio;
  bool get isHostMuted => _policy.hostMuted;
  bool get isInterruptedBySystem => _policy.interruptedBySystem;
  bool get canResumeCallAudio =>
      _androidMediaInterrupted &&
      _policy.interruptedBySystem &&
      _readyForAudioFeedback;

  Future<bool> resumeCallAudio() async {
    if (!canResumeCallAudio || _background) return false;
    final call = _audioSession;
    final accepted = await _bridge.resumeCallAudio();
    // An acknowledgement is not permission to re-open the microphone.
    // The normal focus-gained event reapplies mute, deafen and host policy.
    return accepted && _currentCall(call);
  }

  bool get supportsPushToTalk =>
      _bridge.platformName != 'android' && _bridge.platformName != 'ios';
  bool get _needsMobileUnmute =>
      !supportsPushToTalk && _settings.mobileUnmuteRequired;
  static const _mobileMuteNotice = '手机已改用自由麦，当前保持静音。点麦克风即可开麦。';
  VoiceInputMode get inputMode => _policy.inputMode;
  bool get isPttTransmitting => _policy.pttTransmitting;
  bool get _blockedInput =>
      _windowsAudio != null &&
      (_devices.input == null || _settings.microphoneGainPercent == 0);
  bool get isMicActivelyPublishing =>
      _policy.shouldPublishMicrophone && !_blockedInput;
  List<ChatMessage> get chatMessages =>
      List<ChatMessage>.unmodifiable(_chatMessages);

  List<PlatformAudioDevice> get inputDevices => _devices.inputs;
  List<PlatformAudioDevice> get outputDevices => _devices.outputs;

  /// 供房间页面直接渲染的完整成员列表（自己在最前，房主优先）。
  List<RoomMemberView> get members {
    final currentSession = _session;
    if (currentSession == null) {
      return const <RoomMemberView>[];
    }

    final map = <String, RoomMemberView>{};

    // A quick leave/rejoin creates a new participant ID. Once LiveKit has
    // reported this channel's roster, an older HTTP poll can still enrich
    // matching IDs, but must not bring back participants who already left.
    final liveRoster = _spaceCall && _remoteRosterSession == _audioSession;
    final serverMembers =
        _serverSnapshot?.members ?? const <ServerRoomMember>[];
    for (final m in serverMembers) {
      final isLocal = m.participantId == currentSession.participantId;
      final lkRemote = _liveKitRemotes[m.participantId];
      if (liveRoster && !isLocal && lkRemote == null) continue;
      final peerState = _remotePeerStates[m.participantId];
      map[m.participantId] = RoomMemberView(
        participantId: m.participantId,
        nickname: m.nickname,
        role: m.role,
        isLocal: isLocal,
        isSpeaking: isLocal
            ? _localSpeaking
            : _activeSpeakers.contains(m.participantId),
        isMuted: isLocal
            ? !isMicActivelyPublishing
            : (peerState?.muted ?? lkRemote?.isMuted ?? false),
        isHostMuted: isLocal ? _policy.hostMuted : m.isHostMuted,
        isDeafened: isLocal ? _policy.deafened : (peerState?.deafened ?? false),
        inputMode: isLocal
            ? _policy.inputMode
            : (peerState?.inputMode ?? VoiceInputMode.vad),
        volume: _memberVolumes[m.participantId] ?? 1.0,
        isLiveKitConnected: isLocal || lkRemote != null,
        deviceKind: isLocal ? localVoiceDevice : m.deviceKind,
        rttMs: _memberLatency.read(m.participantId),
      );
    }

    // 2. 兜底确保本地成员一定存在
    map.putIfAbsent(
      currentSession.participantId,
      () => RoomMemberView(
        participantId: currentSession.participantId,
        nickname: currentSession.nickname,
        role: currentSession.role,
        isLocal: true,
        isSpeaking: _localSpeaking,
        isMuted: !isMicActivelyPublishing,
        isHostMuted: _policy.hostMuted,
        isDeafened: _policy.deafened,
        inputMode: _policy.inputMode,
        volume: 1.0,
        isLiveKitConnected: true,
        deviceKind: localVoiceDevice,
        rttMs: _memberLatency.read(currentSession.participantId),
      ),
    );

    // 3. 补齐 LiveKit 已连入但尚未轮询到的远端成员
    for (final entry in _liveKitRemotes.entries) {
      final remote = entry.value;
      if (!map.containsKey(remote.identity)) {
        final peerState = _remotePeerStates[remote.identity];
        map[remote.identity] = RoomMemberView(
          participantId: remote.identity,
          nickname: remote.name,
          role: 'member',
          isLocal: false,
          isSpeaking:
              remote.isSpeaking || _activeSpeakers.contains(remote.identity),
          isMuted: peerState?.muted ?? remote.isMuted,
          isHostMuted: false,
          isDeafened: peerState?.deafened ?? false,
          inputMode: peerState?.inputMode ?? VoiceInputMode.vad,
          volume: _memberVolumes[remote.identity] ?? 1.0,
          isLiveKitConnected: true,
          rttMs: _memberLatency.read(remote.identity),
        );
      }
    }

    final list = map.values.toList();
    list.sort((a, b) {
      if (a.isLocal != b.isLocal) {
        return a.isLocal ? -1 : 1;
      }
      if (a.isHost != b.isHost) {
        return a.isHost ? -1 : 1;
      }
      return a.nickname.compareTo(b.nickname);
    });
    return list;
  }

  /// 初始化平台桥接、加载 profile 配置并绑定事件流。
  Future<void> initialize() async {
    if (_initialized) {
      return;
    }
    await _bridge.initialize();
    if (_liveKit case RealLiveKitAdapter media) {
      media.currentTicket = () => _session?.livekitToken;
      media.renewTicket = _performBackgroundSessionRenew;
      media.displayTicket = () async {
        final current = _session;
        if (current == null || current.isHostMuted) {
          throw StateError('Display audio unavailable');
        }
        final token = await _api.displayAudioToken(
            _settings.serverUrl, current.sessionToken);
        if (_session?.participantId != current.participantId ||
            _session?.roomId != current.roomId || _session?.isHostMuted != false) {
          throw StateError('Session changed');
        }
        return token;
      };
      media.preferDirect = () {
        if (!_readyForAudioFeedback || _openingMedia || _reconnectingSession) {
          return;
        }
        unawaited(
          _handleUnexpectedLiveKitDisconnect(
            const LiveKitDisconnectInfo(reasonName: 'directRestored'),
          ),
        );
      };
    }
    await _bridge.initializeDesktopWindow(title: '托梦');

    _settings = await _profileStore.load();
    if (_bridge.platformName == 'windows' &&
        _settings.legacyEcho &&
        !await requestLegacyEcho(true)) {
      _settings = _settings.copyWith(legacyEcho: false);
      _statusMessage = '兼容回声算法不可用，已沿用默认处理。';
    }
    if (_bridge.platformName == 'windows' &&
        _settings.enhancedNoiseSuppression &&
        !await requestEnhancedNoiseSuppression(true)) {
      _settings = _settings.copyWith(enhancedNoiseSuppression: false);
      _statusMessage = '本机增强降噪启动失败，已沿用原有的声音处理。';
    }
    _policy.setManualMuted(_settings.manualMuted);
    _policy.setDeafened(_settings.deafened);
    if (!supportsPushToTalk && _settings.inputMode == VoiceInputMode.ptt) {
      // Save the safety latch together with the mode. Merely launching the
      // app, or leaving a channel without speaking, must not unlock the mic.
      _settings = _settings.copyWith(
        inputMode: VoiceInputMode.vad,
        mobileUnmuteRequired: true,
      );
      await _profileStore.save(_settings);
    }
    _policy.setInputMode(_settings.inputMode);

    await refreshMicrophonePermission();
    // Windows starts the WebRTC audio engine on the first device query.
    // Keep the login screen and the lobby independent of voice chat.
    if (_bridge.platformName != 'windows') await refreshAudioDevices();

    _bindPlatformEvents();
    _bindLiveKitEvents();

    await _syncDesktopTray();
    _initialized = true;
    _safeNotify();
  }

  void _bindPlatformEvents() {
    _subscriptions.add(
      _bridge.lifecycleEvents.listen((event) {
        unawaited(_handlePlatformLifecycleEvent(event));
      }),
    );
    if (supportsPushToTalk) {
      _subscriptions.add(
        _bridge.pttEvents.listen((event) {
          unawaited(_handlePttKeyEvent(event));
        }),
      );
    }
    _subscriptions.add(
      _bridge.trayActions.listen((action) {
        unawaited(_handleTrayAction(action));
      }),
    );
  }

  void _bindLiveKitEvents() {
    if (_liveKit is RealLiveKitAdapter) {
      _subscriptions.add(
        _liveKit.localAudioChanged.listen((_) {
          _syncMicFeedback();
        }),
      );
    }
    if (_liveKit case MicrophoneHealthSource source) {
      _subscriptions.add(
        source.microphoneRecoveryStream.listen((request) {
          unawaited(_recoverMissingMicrophone(request));
        }),
      );
    }
    _subscriptions.add(
      _liveKit.activeSpeakersStream.listen((ids) {
        _activeSpeakers
          ..clear()
          ..addAll(ids);
        if (!_liveInput) _activeSpeakers.remove(_session?.participantId);
        _safeNotify();
      }),
    );
    _subscriptions.add(
      _liveKit.remoteParticipantsStream.listen((list) {
        if (_disposed || _session == null) return;
        // Speaking and mute changes also emit rosters. Only fetch roles
        // immediately when a new participant ID appears after initial sync.
        final joined = list.any(
          (p) => !_liveKitRemotes.containsKey(p.identity),
        );
        _remoteRosterSession = _audioSession;
        _liveKitRemotes
          ..clear()
          ..addEntries(list.map((p) => MapEntry(p.identity, p)));
        _remotePeerStates.removeWhere(
          (id, _) => !_liveKitRemotes.containsKey(id),
        );
        _memberLatency.retain(
          _session!.participantId,
          _liveKitRemotes.containsKey,
        );
        if (!_reconnectingSession &&
            _connectionPhase == RoomConnectionPhase.connected) {
          if (joined) {
            if (_spaceCall) unawaited(refreshRoomState());
            unawaited(_broadcastLocalState());
            unawaited(_applyRemoteVolumesToLiveKit());
          }
          _channelSounds.roster(
            _liveKitRemotes.keys,
            audible: _canPlayChannelSounds,
          );
        }
        _safeNotify();
      }),
    );
    _subscriptions.add(
      _liveKit.dataMessagesStream.listen(_handleIncomingDataMessage),
    );
    _subscriptions.add(
      _liveKit.networkMetricsStream.listen((metrics) {
        if (!_readyForAudioFeedback) return;
        _networkMetrics = metrics;
        if (_waitingForSender case final reason?) {
          if (_micRunning &&
              isMicActivelyPublishing &&
              (metrics.sendKbps ?? 0) > 0) {
            Diagnostics.event('audio.issue', {
              'phase': 'restored',
              'reason': reason.name,
              'attempt': _micRepairs,
            });
            _waitingForSender = null;
          }
        }
        _memberLatency.sample(
          _session!.participantId,
          metrics,
          share:
              _liveKitRemotes.isNotEmpty &&
              (_liveKit is! RealLiveKitAdapter || _liveKit.canShareLatency),
        );
        _safeNotify();
      }),
    );
    _subscriptions.add(
      _liveKit.localHostMutedStream.listen((hostMuted) {
        unawaited(_handleLocalHostMutedChanged(hostMuted));
      }),
    );
    _subscriptions.add(
      _liveKit.connectionPhaseStream.listen((phase) {
        if (_disposed || !isInRoom) return;
        // A later retry may still be waiting for the room service. Do not
        // show an intermediate transport handshake as a restored call.
        if (_reconnectingSession) {
          if (phase == RoomConnectionPhase.reconnecting) ++_disconnectRevision;
          return;
        }
        final interruptedMs = _recovery.interruptedMs;
        if (phase == RoomConnectionPhase.reconnecting && !_openingMedia) {
          _watchSdkRecovery();
        } else {
          _recovery.endSdkWatch();
        }
        final wasReconnecting =
            _connectionPhase == RoomConnectionPhase.reconnecting;
        _connectionPhase = phase;
        if (phase == RoomConnectionPhase.connected &&
            _bridge.supportsAudioOutputRouteSwitch) {
          unawaited(refreshAudioDevices());
        }
        if (phase != RoomConnectionPhase.connected) {
          _stopMicFeedback();
          _networkMetrics = const NetworkMetricsSnapshot();
          _memberLatency.clear();
        }
        if (phase != RoomConnectionPhase.connected) _channelSounds.suspend();
        if (wasReconnecting &&
            phase == RoomConnectionPhase.connected &&
            !_reconnectingSession &&
            !_openingMedia) {
          unawaited(_handleLiveKitReconnected(interruptedMs));
        }
        _safeNotify();
      }),
    );
    _subscriptions.add(
      _liveKit.disconnectedStream.listen((info) {
        unawaited(_handleUnexpectedLiveKitDisconnect(info));
      }),
    );
  }

  void clearMessages() {
    _errorMessage = null;
    _statusMessage = null;
    _safeNotify();
  }

  Future<void> refreshMicrophonePermission() async {
    try {
      _micPermission = await _bridge.checkMicrophonePermission();
    } catch (_) {
      _micPermission = MicPermissionState.unsupported;
    }
    _safeNotify();
  }

  Future<MicPermissionState> requestMicrophonePermission() async {
    _micPermission = await _bridge.requestMicrophonePermission();
    _safeNotify();
    return _micPermission;
  }

  Future<bool> openSystemAppSettings() => _bridge.openAppSettings();

  void showAudioSettings(bool visible) {
    if (_disposed ||
        _bridge.platformName != 'windows' ||
        _devices.settingsVisible == visible) {
      return;
    }
    _devices.settingsVisible = visible;
    _watchDevices();
    if (visible) unawaited(refreshAudioDevices());
  }

  void _watchDevices() {
    _windowsAudio?.watchDefaultDevices(
      !_disposed && (isInRoom || (_devices.settingsVisible && _devices.loaded)),
    );
  }

  Future<void> refreshAudioDevices() => _queueDevices();

  // Windows can notify a hotplug and a default change in either order.
  // Serialize them so an older switch cannot finish after a newer one.
  Future<void> _queueDevices({bool prepare = false}) {
    final session = _audioSession;
    return _devices.enqueue(() async {
      if (_disposed || session != _audioSession) return;
      try {
        await _refreshDevices(session, prepare);
      } catch (_) {
        if (_disposed || session != _audioSession || _windowsAudio == null) {
          return;
        }
        _devices.warning = '无法确认音频设备，请刷新设备列表。';
        if (isInRoom) {
          _devices.input = null;
          _safeMute();
          if (!prepare) await _applyMicPolicyToLiveKit();
        }
      }
      _safeNotify();
    });
  }

  Future<void> _refreshDevices(int session, bool prepare) async {
    final devices = await _bridge.listAudioDevices();
    final route = await _bridge.getCurrentAudioOutputRoute();
    if (_disposed || session != _audioSession) return;
    _devices.available = devices;
    _devices.route = route;
    if (_windowsAudio == null) return;
    _devices.loaded = true;
    _watchDevices();
    final plan = _devices.plan(
      _settings.selectedInputDeviceId,
      _settings.selectedOutputDeviceId,
    );
    final warnings = plan.warnings;
    final input = plan.input;
    final fallback = plan.output;
    if (isInRoom) {
      final previous = _devices.input;
      final lost = plan.lost;
      if (input == null || lost) {
        _pttReleaseTimer?.cancel();
        _safeMute();
        _statusMessage = '麦克风断开，已静音。确认设备后请手动开麦。';
        if (!prepare) await _applyMicPolicyToLiveKit();
      }
      if (_disposed || session != _audioSession) return;
      if (prepare || previous != input) {
        // An old room response is invalid on a new mic, even when the
        // speaker is unchanged. Keep the PTT key state and mute policy.
        _micRunning = false;
        _syncMicFeedback();
        final ok = input != null && await _bridge.selectAudioInputDevice(input);
        if (_disposed || session != _audioSession) return;
        _devices.input = ok ? input : null;
        if (!ok && input != null) {
          warnings.add('麦克风切换失败，已静音。请刷新设备后重试。');
          _safeMute();
        }
        if (!prepare && !lost && input != null) {
          await _applyMicPolicyToLiveKit();
        }
      }
      if (_disposed || session != _audioSession) return;
      if (prepare || _devices.output != fallback) {
        final ok =
            fallback != null && await _bridge.selectAudioOutputDevice(fallback);
        if (_disposed || session != _audioSession) return;
        _devices.output = ok ? fallback : null;
        if (ok && _settings.speakerModes.isNotEmpty) {
          _settings = _settings.copyWith(
            playbackMode:
                _settings.speakerModes[_devices.output] ?? PlaybackMode.auto,
          );
        }
        if (!prepare) _syncMicFeedback();
        if (!ok && fallback != null) warnings.add('输出切换失败，请刷新设备后重试。');
      }
      if (!prepare && _policy.manualMuted && (lost || _devices.input == null)) {
        await _syncBackgroundAndTray();
        await _broadcastLocalState();
      }
    }
    if (_disposed || session != _audioSession) return;
    _devices.warning = warnings.isEmpty ? null : warnings.join(' ');
  }

  Future<void> _prepareWindowsCall() async {
    if (_bridge.platformName != 'windows' && _windowsAudio == null) return;
    final generation = _audioSession;
    await _queueDevices(prepare: true);
    if (_currentCall(generation)) await _applyGain();
  }

  Future<void> _applyGain() async {
    final controls = _windowsAudio;
    if (controls == null || !isInRoom || _disposed) return;
    final revision = ++_gainRevision;
    final percent = _settings.microphoneGainPercent;
    var ok = false;
    try {
      ok = await controls.setMicrophoneGain(percent);
    } catch (_) {
      ok = false;
    }
    if (_disposed || revision != _gainRevision) return;
    _microphoneGainError = ok || percent == 0
        ? null
        : '麦克风音量未能应用。请恢复 100% 或换用单声道麦克风。';
    _safeNotify();
  }

  Future<void> setMicrophoneGainPercent(int percent) async {
    final wasSilent = _settings.microphoneGainPercent == 0;
    _settings = _settings.copyWith(microphoneGainPercent: percent);
    _gainSave?.cancel();
    _gainSave = Timer(const Duration(milliseconds: 180), () {
      unawaited(_profileStore.save(_settings));
    });
    _safeNotify();
    if (!isInRoom || _windowsAudio == null) return;
    final silent = _settings.microphoneGainPercent == 0;
    final applying = _applyGain();
    if (!silent) await applying;
    // At 0% stop the outgoing track even if the hardware cannot process gain.
    if (!_disposed && isInRoom && silent != wasSilent) {
      await _applyMicPolicyToLiveKit();
      await _broadcastLocalState();
    }
    if (silent) await applying;
  }

  /// 更新并持久化服务器地址、昵称等基础配置。
  Future<void> updateConnectionPrefs({
    String? serverUrl,
    String? nickname,
    String? lastRoomName,
  }) async {
    final normalizedServer = serverUrl == null
        ? _settings.serverUrl
        : (InviteLinkParser.normalizeServerUrl(serverUrl) ?? serverUrl.trim());
    _settings = _settings.copyWith(
      serverUrl: normalizedServer,
      nickname: nickname ?? _settings.nickname,
      lastRoomName: lastRoomName ?? _settings.lastRoomName,
    );
    await _profileStore.save(_settings);
    _safeNotify();
  }

  /// 检测服务端 `/healthz`。
  Future<ServerHealth?> testServerConnection(String rawServerUrl) async {
    final checked = InviteLinkParser.validateServerUrl(rawServerUrl);
    if (checked.url == null) {
      _errorMessage =
          checked.error ??
          '服务器地址无效，请输入如 http://127.0.0.1:8780 或 https://voice.example.com';
      _safeNotify();
      return null;
    }
    final normalized = checked.url!;
    _busy = true;
    _errorMessage = null;
    _statusMessage = null;
    _safeNotify();

    try {
      final health = await _api.checkHealth(normalized);
      _lastHealth = health;
      _settings = _settings.copyWith(serverUrl: normalized);
      await _profileStore.save(_settings);
      _statusMessage = health.livekitReady
          ? '服务器连接正常（版本 ${health.version}，LiveKit 就绪）'
          : '服务器已连通（版本 ${health.version}，等待语音内核就绪）';
      return health;
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      return null;
    } finally {
      _busy = false;
      _safeNotify();
    }
  }

  Future<bool> _ensureMicPermissionBeforeJoin() async {
    var state = await _bridge.checkMicrophonePermission();
    if (state != MicPermissionState.granted) {
      state = await _bridge.requestMicrophonePermission();
    }
    _micPermission = state;
    if (state == MicPermissionState.granted ||
        state == MicPermissionState.unsupported) {
      return true;
    }
    if (_listeningOnly) {
      _statusMessage = _permissionNotice;
      return true;
    }
    _errorMessage = state == MicPermissionState.permanentlyDenied
        ? '麦克风权限已被系统永久拒绝，请前往系统设置开启后再进入语音房'
        : '需要麦克风权限才能进入语音房通话';
    _safeNotify();
    return false;
  }

  /// 创建私有语音房并连入 LiveKit。
  Future<bool> createRoom({
    required String serverUrl,
    required String nickname,
    String? roomName,
    String? createSecret,
  }) async {
    if (_leaving != null) await _leaving;
    if (_disposed || isBusy || isInRoom) return false;
    final checkedServer = InviteLinkParser.validateServerUrl(serverUrl);
    final trimmedNick = nickname.trim();
    if (checkedServer.url == null) {
      _errorMessage = checkedServer.error ?? '请先填写合法的服务器地址（http:// 或 https://）';
      _safeNotify();
      return false;
    }
    final normalizedServer = checkedServer.url!;
    if (trimmedNick.isEmpty || trimmedNick.length > 24) {
      _errorMessage = '昵称长度需在 1～24 个字符之间';
      _safeNotify();
      return false;
    }
    if (!await _ensureMicPermissionBeforeJoin() ||
        _disposed ||
        isBusy ||
        isInRoom) {
      return false;
    }

    _busy = true;
    _errorMessage = null;
    _statusMessage = null;
    _safeNotify();

    try {
      final effectiveRoomName = (roomName ?? '').trim().isEmpty
          ? '托梦小队'
          : roomName!.trim();
      _settings = _settings.copyWith(
        serverUrl: normalizedServer,
        nickname: trimmedNick,
        lastRoomName: effectiveRoomName,
      );
      await _profileStore.save(_settings);

      final session = await _api.createRoom(
        serverUrl: normalizedServer,
        nickname: trimmedNick,
        clientId: _settings.clientId,
        roomName: effectiveRoomName,
        createSecret: createSecret,
      );
      await _enterRoomWithSession(session);
      return true;
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      return false;
    } catch (e) {
      _errorMessage = '建立语音连接失败：$e';
      return false;
    } finally {
      _busy = false;
      _safeNotify();
    }
  }

  /// 使用邀请码加入语音房并连入 LiveKit。
  Future<bool> joinRoom({
    required String serverUrl,
    required String inviteCode,
    required String nickname,
  }) async {
    if (_leaving != null) await _leaving;
    if (_disposed || isBusy || isInRoom) return false;
    final checkedServer = InviteLinkParser.validateServerUrl(serverUrl);
    final trimmedNick = nickname.trim();
    final trimmedCode = inviteCode.trim();
    if (checkedServer.url == null) {
      _errorMessage = checkedServer.error ?? '请先填写合法的服务器地址（http:// 或 https://）';
      _safeNotify();
      return false;
    }
    final normalizedServer = checkedServer.url!;
    if (trimmedCode.isEmpty) {
      _errorMessage = '请输入或粘贴邀请码';
      _safeNotify();
      return false;
    }
    if (trimmedNick.isEmpty || trimmedNick.length > 24) {
      _errorMessage = '昵称长度需在 1～24 个字符之间';
      _safeNotify();
      return false;
    }
    if (!await _ensureMicPermissionBeforeJoin() ||
        _disposed ||
        isBusy ||
        isInRoom) {
      return false;
    }

    _busy = true;
    _errorMessage = null;
    _statusMessage = null;
    _safeNotify();

    try {
      _settings = _settings.copyWith(
        serverUrl: normalizedServer,
        nickname: trimmedNick,
      );
      await _profileStore.save(_settings);

      final session = await _api.joinRoom(
        serverUrl: normalizedServer,
        inviteCode: trimmedCode,
        nickname: trimmedNick,
        clientId: _settings.clientId,
      );
      await _enterRoomWithSession(session);
      return true;
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      return false;
    } catch (e) {
      _errorMessage = '加入语音房失败：$e';
      return false;
    } finally {
      _busy = false;
      _safeNotify();
    }
  }

  /// A space survives disconnects. Only join its live audio on explicit action.
  Future<void> enterSpaceVoice(
    Future<RoomSessionData> Function() admit, {
    String? inviteCode,
    bool startMuted = false,
    bool firstVisit = false,
    bool startDeafened = false,
  }) async {
    if (_leaving != null) await _leaving;
    if (_disposed || isBusy || isInRoom) return;
    _busy = true;
    final admission = ++_admission;
    clearMessages();
    try {
      if (!await _ensureMicPermissionBeforeJoin()) return;
      final session = await admit();
      _spaceCall = true;
      _firstVoiceNotice = firstVisit;
      _spaceInviteCode = inviteCode;
      await _enterRoomWithSession(
        session,
        muted: firstVisit || startMuted,
        deafened: startDeafened,
      );
    } finally {
      if (admission == _admission) {
        if (!isInRoom) _spaceCall = false;
        _busy = false;
      }
      _safeNotify();
    }
  }

  Future<void> _enterRoomWithSession(
    RoomSessionData session, {
    bool muted = false,
    bool deafened = false,
  }) async {
    final before = _audioSession;
    try {
      await _connectSession(session, muted: muted, deafened: deafened);
      if (!_disposed &&
          _session?.participantId == session.participantId &&
          _connectionPhase == RoomConnectionPhase.connected) {
        _channelSounds.entered(
          _liveKitRemotes.keys,
          audible: _canPlayChannelSounds,
        );
      }
    } catch (_) {
      // Do not strand the UI or the server member if the media handshake failed.
      if (_disposed ||
          (_audioSession != before &&
              (_audioSession != before + 1 ||
                  _session?.participantId != session.participantId))) {
        return;
      }
      _session ??= session;
      await leaveRoom();
      rethrow;
    }
  }

  Future<void> _connectSession(
    RoomSessionData session, {
    bool muted = false,
    bool deafened = false,
  }) async {
    final wsChecked = TransportSecurityPolicy.validateWebSocketUri(
      session.livekitUrl,
    );
    if (wsChecked.uri == null) {
      throw ApiException(
        code: ApiErrorCode.invalidInput,
        message:
            wsChecked.error ?? TransportSecurityPolicy.publicWsRejectedMessage,
      );
    }

    final audioSession = ++_audioSession;
    _voiceReplaced = false;
    _session = session;
    _levels.clear();
    if (_liveKit is RealLiveKitAdapter) {
      _liveKit.waitForMemberIdentity =
          _spaceCall && _settings.listeningLevels.containsValue(0);
    }
    _connectionPhase = RoomConnectionPhase.connecting;
    _openingMedia = true;
    _serverSnapshot = null;
    _chatMessages.clear();
    _activeSpeakers.clear();
    _liveKitRemotes.clear();
    _remotePeerStates.clear();
    _networkMetrics = const NetworkMetricsSnapshot();
    _memberLatency.clear();

    _policy.enterRoom(
      muted:
          muted ||
          _settings.manualMuted ||
          _needsMobileUnmute ||
          _listeningOnly,
      deafened: deafened || _settings.deafened,
      hostMuted: session.isHostMuted,
    );
    if (_needsMobileUnmute) _statusMessage = _mobileMuteNotice;
    _policy.setInputMode(_settings.inputMode);
    _safeNotify();
    if (!_currentCall(audioSession)) return;
    if (_bridge.platformName == 'android') {
      // Start while the activity is visible, before the media handshake.
      await _bridge.startCallBackgroundSession(_buildNotificationConfig());
      if (!_currentCall(audioSession)) return;
    }
    await _prepareVoiceQuality();
    if (!_currentCall(audioSession)) return;
    await _prepareWindowsCall();
    if (_disposed || audioSession != _audioSession) return;

    await _applyRemoteVolumesToLiveKit();
    if (_disposed || audioSession != _audioSession) return;
    final revision = _disconnectRevision;
    await _liveKit.connect(
      url: session.livekitUrl,
      token: session.livekitToken,
      audioProcessing: _settings.audioProcessing,
      // A mute or device loss can arrive during the handshake. Start closed
      // and publish exactly what the current policy permits once connected.
      initialMicEnabled: false,
      inputDeviceId: _inputId,
      outputDeviceId: _outputId,
    );

    if (!_currentCall(audioSession)) return;
    // A newer device may have taken this seat during the media handshake.
    // Keep the microphone closed until the admission is checked again.
    if (_spaceCall) await refreshRoomState();
    if (!_currentCall(audioSession)) return;
    if (revision != _disconnectRevision) {
      throw const ApiException(
        code: ApiErrorCode.livekitUnavailable,
        message: '',
      );
    }
    _openingMedia = false;
    _connectionPhase = RoomConnectionPhase.connected;
    await _applyMicPolicyToLiveKit();
    if (!_currentCall(audioSession)) return;

    // 启用后台通话保活、Windows 全局 PTT（如处于 PTT 模式）与托盘状态同步。
    if (_bridge.platformName == 'android') {
      await _bridge.updateCallBackgroundSession(_buildNotificationConfig());
    } else {
      await _bridge.startCallBackgroundSession(_buildNotificationConfig());
    }
    if (!_currentCall(audioSession)) return;
    await _configureGlobalPttIfSupported();
    if (!_currentCall(audioSession)) return;
    await _syncDesktopTray();
    await _broadcastLocalState();
    if (!_currentCall(audioSession)) return;

    // 启动房间状态同步与会话续期定时任务。
    _scheduleSessionRenewal(session);
    _startRoomStatePolling();
    if (!_spaceCall) unawaited(refreshRoomState());
  }

  /// 主动离开房间并释放媒体连接与后台通话保活。
  Future<void> leaveRoom({String? notice, bool keepForMove = false}) {
    // Do not admit another call until the old /leave has completed. The
    // service may otherwise reuse the same participant for a rapid rejoin.
    return _leaving ??= _leaveCurrentRoom(notice, keepForMove).whenComplete(() {
      _leaving = null;
      _safeNotify();
    });
  }

  Future<void> _leaveCurrentRoom(String? notice, bool keepForMove) async {
    _stopMicFeedback();
    final current = _session;
    if (current != null) {
      Diagnostics.event('voice.leave', {'phase': 'start'});
      if (_reconnectingSession && _recovery.hasDeadline) {
        Diagnostics.event('voice.reconnect', {
          'phase': 'cancelled',
          'reason': 'leave',
        });
      }
    }
    final server = _settings.serverUrl;
    final audible = _canPlayChannelSounds;
    _channelSounds.suspend();
    _cancelTimers();
    if (_spaceCall) {
      ++_admission;
      _busy = false;
    }
    _session = null;
    ++_audioSession;
    _androidMediaInterrupted = false;
    _playingOtherMedia = false;
    _openingMedia = false;
    _recoveringMic = null;
    _micRepairWindow = null;
    _waitingForSender = null;
    _micRepairs = 0;
    ++_gainRevision;
    _devices.input = null;
    _devices.output = null;
    _microphoneGainError = null;
    _watchDevices();
    ++_micRevision;
    _microphoneError = null;
    _spaceCall = false;
    _firstVoiceNotice = false;
    _spaceInviteCode = null;
    _levels.clear();
    _serverSnapshot = null;
    _connectionPhase = RoomConnectionPhase.idle;
    _activeSpeakers.clear();
    _liveKitRemotes.clear();
    _remotePeerStates.clear();
    _chatMessages.clear();
    _networkMetrics = const NetworkMetricsSnapshot();
    _memberLatency.clear();
    _policy.resetForLeave();

    if (_bridge.supportsGlobalPtt) {
      await _bridge.configureGlobalPtt(
        enabled: false,
        binding: _settings.pttKeyBinding,
      );
    }

    await _liveKit.disconnect();
    await _bridge.stopCallBackgroundSession();
    if (current != null && _session == null) {
      _channelSounds.left(audible: audible && _canPlayChannelSounds);
    }
    await _syncDesktopTray();

    if (current != null && server.isNotEmpty && !keepForMove) {
      try {
        await _api.leaveRoom(
          serverUrl: server,
          roomId: current.roomId,
          sessionToken: current.sessionToken,
        );
      } on ApiException catch (e) {
        // LiveKit may notify us of removal before the next status poll.
        Diagnostics.event('voice.leave', {
          'phase': 'failed',
          'code': Diagnostics.code(e),
        }, level: 'warn');
        // The old participant's /leave distinguishes takeover from a kick.
        if (e.code == ApiErrorCode.voiceReplaced) {
          _voiceReplaced = true;
          notice = e.displayMessage;
        }
      } catch (e) {
        // 离房通知失败不影响本地立即退出。
        Diagnostics.event('voice.leave', {
          'phase': 'failed',
          'code': Diagnostics.code(e),
        }, level: 'warn');
      }
    }

    if (current != null) {
      Diagnostics.event('voice.leave', {'phase': 'complete'});
    }
    _statusMessage = notice;
    _safeNotify();
  }

  /// 切换手动静音（最高优先级）。
  Future<void> toggleMute() => setManualMuted(!_policy.manualMuted);

  void _safeMute() {
    _policy.triggerSafeMute();
    if (!_settings.manualMuted) unawaited(_rememberControls(muted: true));
  }

  // Update the profile snapshot before yielding so an immediate leave,
  // another settings write or a late microphone callback cannot undo mute.
  Future<void> _rememberControls({bool? muted, bool? deafened}) async {
    _settings = _settings.copyWith(
      manualMuted: muted,
      deafened: deafened,
      mobileUnmuteRequired: muted == false ? false : null,
    );
    try {
      await _profileStore.save(_settings);
    } catch (_) {
      if (_disposed) return;
      _statusMessage = '声音开关仅在本次运行中生效，下次启动请确认麦克风状态。';
      _safeNotify();
    }
  }

  bool get _readyForAudioFeedback =>
      !_disposed &&
      isInRoom &&
      !_reconnectingSession &&
      _connectionPhase == RoomConnectionPhase.connected;

  Future<void> setManualMuted(bool muted) async {
    if (_disposed ||
        !isInRoom ||
        (!muted && (_firstVoiceNotice || isHostMuted))) {
      return;
    }
    if (_policy.manualMuted == muted) return;
    if (!muted && _listeningOnly) {
      final generation = _audioSession;
      await _ensureMicPermissionBeforeJoin();
      if (!_currentCall(generation) ||
          isHostMuted ||
          _firstVoiceNotice ||
          _listeningOnly) {
        _safeNotify();
        return;
      }
      if (_statusMessage == _permissionNotice) _statusMessage = null;
      await _bridge.updateCallBackgroundSession(_buildNotificationConfig());
      if (!_currentCall(generation) || isHostMuted) return;
    }
    _pttReleaseTimer?.cancel();
    final wasOpen = isMicActivelyPublishing;
    final manual = _readyForAudioFeedback && inputMode == VoiceInputMode.vad;
    _policy.setManualMuted(muted);
    final applying = _applyMicPolicyToLiveKit();
    final revision = _micRevision;
    final saving = muted ? _rememberControls(muted: true) : null;
    await applying;
    await saving;
    if (_disposed || revision != _micRevision) return;
    if (!muted && _microphoneError == null && !_policy.manualMuted) {
      if (_statusMessage == _mobileMuteNotice) _statusMessage = null;
      await _rememberControls(muted: false);
      if (_disposed || revision != _micRevision) return;
    } else if (!muted && _microphoneError != null) {
      _safeMute();
      await _applyMicPolicyToLiveKit();
      if (_disposed || _micRevision != revision + 1) return;
      _microphoneError ??= '开麦失败，已保持静音。请检查设备后再点开麦。';
    }
    final changed =
        manual &&
        _readyForAudioFeedback &&
        _microphoneError == null &&
        wasOpen != isMicActivelyPublishing;
    if (changed) {
      _channelSounds.microphone(muted: muted, audible: _canPlayChannelSounds);
    }
    _safeNotify();
    await _broadcastLocalState(micChangedByUser: changed);
    await _syncBackgroundAndTray();
  }

  /// 切换闭耳（屏蔽所有远端声音 + 暂停发麦，但不覆写用户的手动静音意图）。
  Future<void> toggleDeafen() async {
    if (_disposed || !isInRoom) return;
    _pttReleaseTimer?.cancel();
    _policy.toggleDeafened();
    final saving = _rememberControls(deafened: _policy.deafened);
    _channelSounds.headphones(
      deafened: _policy.deafened,
      audible:
          _readyForAudioFeedback &&
          channelSoundsEnabled &&
          !_policy.interruptedBySystem,
    );
    await _applyMicPolicyToLiveKit();
    await _applyRemoteVolumesToLiveKit();
    await saving;
    await _syncBackgroundAndTray();
    await _broadcastLocalState();
    _safeNotify();
  }

  /// 切换自由麦（VAD）与按键说话（PTT）。
  Future<void> setInputMode(VoiceInputMode mode) async {
    if (!supportsPushToTalk) return;
    _pttReleaseTimer?.cancel();
    _policy.setInputMode(mode);
    _pttDown = false;
    _syncMicFeedback();
    _settings = _settings.copyWith(inputMode: mode);
    await _profileStore.save(_settings);
    await _configureGlobalPttIfSupported();
    if (isInRoom) {
      await _applyMicPolicyToLiveKit();
      await _broadcastLocalState();
    }
    _safeNotify();
  }

  /// 桌面端按住或松开发言按钮。
  Future<void> setManualPttHeld(bool pressed) async {
    if (!supportsPushToTalk) return;
    await _handlePttKeyEvent(
      PttKeyEvent(
        pressed: pressed,
        virtualKeyCode: _settings.pttVirtualKeyCode,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// 配置 Windows 全局 PTT 热键与松手延尾。
  Future<void> setPttBinding(PttKeyBinding binding) async {
    if (!supportsPushToTalk) return;
    if (_policy.inputMode == VoiceInputMode.ptt) {
      _pttReleaseTimer?.cancel();
      _pttDown = false;
      _policy.setPttTransmitting(false);
      _syncMicFeedback();
    }
    _settings = _settings.copyWith(
      pttVirtualKeyCode: binding.virtualKeyCode,
      pttModifiers: binding.modifiers,
    );
    await _configureGlobalPttIfSupported();
    if (isInRoom && _policy.inputMode == VoiceInputMode.ptt) {
      await _applyMicPolicyToLiveKit();
      await _broadcastLocalState();
    }
    await _profileStore.save(_settings);
    _safeNotify();
  }

  Future<void> setGameTools({
    bool? hud,
    bool? passthrough,
    bool? hotkeys,
    int? releaseMs,
  }) async {
    if (_disposed || _bridge.platformName != 'windows') return;
    _settings = _settings.copyWith(
      gameHud: hud,
      gameHudPassthrough: passthrough,
      callHotkeys: hotkeys,
      pttReleaseDelayMs: releaseMs?.clamp(0, 1000),
    );
    _safeNotify();
    await _profileStore.save(_settings);
  }

  Future<void> setVoiceSensitivity(int sensitivity) async {
    if (_disposed) return;
    _settings = _settings.copyWith(voiceSensitivity: sensitivity);
    _safeNotify();
    await _profileStore.save(_settings);
  }

  Future<void> _prepareVoiceQuality() async {
    await _qualityQueue;
    if (_disposed || !isInRoom) return;
    if (_liveKit case VoiceQualityControls controls) {
      await controls.setVoiceQuality(_settings.voiceQuality);
    }
    _voiceQualityError = null;
  }

  Future<void> setVoiceQuality(VoiceQuality quality) {
    return _qualityQueue = (_qualityQueue ?? Future<void>.value()).then((
      _,
    ) async {
      if (_disposed) return;
      try {
        if (_liveKit case VoiceQualityControls controls) {
          await controls.setVoiceQuality(quality);
        }
      } catch (_) {
        _voiceQualityError = '未能确认当前音质，请重新选择音质档位。';
        _safeNotify();
        return;
      }
      if (_disposed) return;
      _settings = _settings.copyWith(voiceQuality: quality);
      _voiceQualityError = null;
      try {
        await _profileStore.save(_settings);
      } catch (_) {
        _voiceQualityError = '本次音质已设置，但未能保存到本机。重新选择可再试一次。';
      }
      _safeNotify();
    });
  }

  /// 静音时只保存选择，下一次开麦由适配器应用，不能为了改设置而开麦。
  Future<void> updateAudioProcessing(AudioProcessingSettings next) async {
    _settings = _settings.copyWith(audioProcessing: next);
    _safeNotify();
    await _profileStore.save(_settings);
    if (!_disposed &&
        isInRoom &&
        _policy.shouldPublishMicrophone &&
        identical(_settings.audioProcessing, next)) {
      await _applyMicPolicyToLiveKit();
    }
    _safeNotify();
  }

  Future<void> retryMicrophoneSettings() async {
    if (!_disposed && isInRoom && _policy.shouldPublishMicrophone) {
      await _applyMicPolicyToLiveKit(forceRestartTrack: true);
      _safeNotify();
    }
  }

  Future<void> setShareQuality(ShareSettings settings) async {
    if (_disposed) return;
    final choice = settings.bounded(allowAudio:false);
    _settings = _settings.copyWith(
      shareWidth:choice.width,
      shareHeight:choice.height,
      shareFps:choice.fps,
      shareKbps:choice.bitrateKbps,
    );
    _safeNotify();
    try {
      await _profileStore.save(_settings);
    } catch (_) {
      _statusMessage = '本次已调整共享画质，重启后可能需要重新设置';
      _safeNotify();
    }
  }

  Future<void> setAutoBalanceTeammates(bool enabled) async {
    if (_disposed || _settings.autoBalanceTeammates == enabled) return;
    _settings = _settings.copyWith(autoBalanceTeammates: enabled);
    _safeNotify();
    await _applyRemoteVolumesToLiveKit();
    if (_disposed || _settings.autoBalanceTeammates != enabled) return;
    try {
      await _profileStore.save(_settings);
    } catch (_) {
      _statusMessage = '本次已调整队友音量平衡，重启后可能需要重新设置';
      _safeNotify();
    }
  }

  /// 调节单个远端成员的收听音量（0% ~ 200%）。
  Future<void> setMemberVolume(String participantId, double volume) async {
    final clamped = RoomMemberView.listeningVolume(volume);
    final levels = _levels.persist(
      participantId,
      clamped,
      _settings.listeningLevels,
    );
    if (levels != null) {
      _settings = _settings.copyWith(listeningLevels: levels);
      if (_liveKit is RealLiveKitAdapter) {
        _liveKit.waitForMemberIdentity = _spaceCall && levels.containsValue(0);
      }
    }
    _safeNotify();
    await _applyRemoteVolumesToLiveKit();
    if (levels != null && identical(_settings.listeningLevels, levels)) {
      try {
        await _profileStore.save(_settings);
      } catch (_) {
        _statusMessage = '本次音量已调整，重进后可能需要重新设置';
        _safeNotify();
      }
    }
  }

  /// 切换桌面音频输入设备（严禁破坏手动静音状态）。
  Future<void> selectInputDevice(String deviceId) async {
    if (_windowsAudio != null) {
      _settings = _settings.copyWith(
        selectedInputDeviceId: deviceId,
        clearSelectedInputDevice: DeviceAudioCoordinator.followsSystem(
          deviceId,
        ),
      );
      await _profileStore.save(_settings);
      await refreshAudioDevices();
      return;
    }
    final ok = await _bridge.selectAudioInputDevice(deviceId);
    if (!ok) {
      return;
    }
    _settings = _settings.copyWith(selectedInputDeviceId: deviceId);
    await _profileStore.save(_settings);
    await refreshAudioDevices();
    if (isInRoom) {
      await _applyMicPolicyToLiveKit(
        forceRestartTrack: _policy.shouldPublishMicrophone,
      );
    }
    _safeNotify();
  }

  /// 切换桌面音频输出设备（严禁破坏手动静音状态）。
  Future<void> selectOutputDevice(String deviceId) async {
    if (_windowsAudio != null) {
      _settings = _settings.copyWith(
        selectedOutputDeviceId: deviceId,
        clearSelectedOutputDevice: DeviceAudioCoordinator.followsSystem(
          deviceId,
        ),
      );
      await _profileStore.save(_settings);
      await refreshAudioDevices();
      return;
    }
    final ok = await _bridge.selectAudioOutputDevice(deviceId);
    if (!ok) {
      return;
    }
    _settings = _settings.copyWith(selectedOutputDeviceId: deviceId);
    await _profileStore.save(_settings);
    await refreshAudioDevices();
    _safeNotify();
  }

  /// 切换移动端输出路由（蓝牙 / 扬声器 / 听筒；严禁破坏手动静音状态）。
  Future<void> selectAudioOutputRoute(AudioOutputRoute route) async {
    final generation = _audioSession;
    if (!_readyForAudioFeedback ||
        switchingOutput ||
        !_bridge.supportsAudioOutputRouteSwitch ||
        _policy.interruptedBySystem) {
      return;
    }
    _routeRequest = generation;
    _safeNotify();
    try {
      final accepted = await _bridge.setAudioOutputRoute(route);
      // Android accepts a routing request before the device actually changes.
      // Don't store a preference or light up the button on acknowledgement.
      for (var i = 0; i < (accepted ? 9 : 1); i++) {
        if (i > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        if (!_currentCall(generation) ||
            !_readyForAudioFeedback ||
            _policy.interruptedBySystem) {
          return;
        }
        final actual = await _bridge.getCurrentAudioOutputRoute();
        if (!_currentCall(generation) ||
            !_readyForAudioFeedback ||
            _policy.interruptedBySystem) {
          return;
        }
        _devices.route = actual;
        if (actual != route || !accepted) continue;
        _settings = _settings.copyWith(preferredOutputRoute: actual);
        await _profileStore.save(_settings);
        return;
      }
    } catch (_) {
      if (_currentCall(generation)) await refreshAudioDevices();
    } finally {
      if (_routeRequest == generation) {
        _routeRequest = null;
        _safeNotify();
      }
    }
  }

  Future<void> setChannelSoundsEnabled(bool enabled) async {
    _settings = _settings.copyWith(channelSoundsEnabled: enabled);
    if (!enabled) _channelSounds.silence();
    _safeNotify();
    await _profileStore.save(_settings);
  }

  /// 更新“自动检查更新 / 空闲自动更新”偏好。
  Future<void> updateAutoUpdatePrefs({
    bool? autoCheckUpdates,
    bool? autoUpdateWhenIdle,
    int? dismissedUpdateBuild,
  }) async {
    _settings = _settings.copyWith(
      autoCheckUpdates: autoCheckUpdates,
      autoUpdateWhenIdle: autoUpdateWhenIdle,
      dismissedUpdateBuild: dismissedUpdateBuild,
    );
    await _profileStore.save(_settings);
    _safeNotify();
  }

  /// 发送房间临时文字聊天（Topic: `tuomeng.chat`，仅内存保留 100 条）。
  Future<bool> sendChatMessage(String rawText) async {
    final current = _session;
    if (current == null) {
      return false;
    }
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    final clipped = trimmed.length > ChatMessage.maxLength
        ? trimmed.substring(0, ChatMessage.maxLength)
        : trimmed;
    final message = ChatMessage(
      id: _uuid.v4(),
      senderId: current.participantId,
      senderName: current.nickname,
      text: clipped,
      sentAtMs: DateTime.now().millisecondsSinceEpoch,
      isLocal: true,
    );
    _appendChatMessage(message);
    _safeNotify();
    try {
      await _liveKit.publishData(
        topic: ChatMessage.topic,
        payload: message.encodeBytes(),
        reliable: true,
      );
      return true;
    } catch (_) {
      _errorMessage = '消息发送失败，请检查网络连接';
      _safeNotify();
      return false;
    }
  }

  // ==================== 房主管控操作 ====================

  Future<void> toggleRoomLock() async {
    final current = _session;
    if (current == null || !current.isHost) {
      return;
    }
    try {
      final nextLocked = await _api.setRoomLocked(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
        locked: !isRoomLocked,
      );
      _session = current.copyWith(isLocked: nextLocked);
      _statusMessage = nextLocked ? '已锁定房间，新成员暂不可加入' : '已解锁房间';
      await refreshRoomState();
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      _safeNotify();
    }
  }

  Future<void> rotateInviteCode() async {
    final current = _session;
    if (current == null || !current.isHost) {
      return;
    }
    try {
      final rotated = await _api.rotateInvite(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
      );
      _session = current.copyWith(
        inviteCode: rotated.inviteCode,
        inviteLink: rotated.inviteLink,
      );
      _statusMessage = '已更换新邀请码，旧邀请码立刻失效';
      await refreshRoomState();
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      _safeNotify();
    }
  }

  Future<void> revokeInviteCode() async {
    final current = _session;
    if (current == null || !current.isHost) {
      return;
    }
    try {
      await _api.revokeInvite(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
      );
      _session = current.copyWith(clearInviteCode: true, clearInviteLink: true);
      _statusMessage = '已撤销邀请码，房内现有成员不受影响';
      await refreshRoomState();
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      _safeNotify();
    }
  }

  Future<void> kickMember(String targetParticipantId) async {
    final current = _session;
    if (current == null || !current.isHost) {
      return;
    }
    try {
      await _api.kickParticipant(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
        targetParticipantId: targetParticipantId,
      );
      _statusMessage = '已将成员移出房间并拉黑本房';
      await refreshRoomState();
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      _safeNotify();
    }
  }

  Future<void> setMemberHostMuted(
    String targetParticipantId,
    bool muted,
  ) async {
    final current = _session;
    if (current == null || !current.isHost) {
      return;
    }
    try {
      await _api.setParticipantHostMuted(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
        targetParticipantId: targetParticipantId,
        muted: muted,
      );
      _statusMessage = muted ? '已由服务端禁止该成员发言' : '已解除该成员服务端禁麦';
      await refreshRoomState();
    } on ApiException catch (e) {
      _errorMessage = e.displayMessage;
      _safeNotify();
    }
  }

  /// 刷新服务端房间权威状态（角色顺延、锁房、禁麦、邀请状态）。
  Future<void> refreshRoomState() => _refreshRoomState();

  Future<void> _refreshRoomState({
    bool probeVoice = false,
    bool confirmRecovery = false,
    bool retryRenewal = true,
  }) async {
    final current = _session;
    if (current == null ||
        _settings.serverUrl.isEmpty ||
        (_reconnectingSession && !confirmRecovery)) {
      return;
    }
    final generation = _audioSession;
    final request = ++_snapshotRequest;
    final checkVoice =
        _readyForAudioFeedback &&
        !_openingMedia &&
        !_recovery.probing &&
        (probeVoice ||
            _missingVoice ||
            (_bridge.platformName == 'android' &&
                (_background || _resumeChecks > 0)));
    bool stale() =>
        !_currentCall(generation) ||
        request != _snapshotRequest ||
        _session?.sessionToken != current.sessionToken;
    try {
      final snapshot = await _api.getRoomState(
        serverUrl: _settings.serverUrl,
        roomId: current.roomId,
        sessionToken: current.sessionToken,
        checkVoice: checkVoice,
      );
      if (stale() ||
          _session?.participantId != current.participantId ||
          _session?.roomId != current.roomId) {
        if (confirmRecovery) throw StateError('Superseded voice check');
        return;
      }
      final selfInServer = snapshot.members
          .where((m) => m.participantId == current.participantId)
          .firstOrNull;
      if (confirmRecovery &&
          (snapshot.roomId != current.roomId || selfInServer == null)) {
        throw const ApiException(code: ApiErrorCode.unauthorized, message: '');
      }
      _serverSnapshot = snapshot;
      if (_spaceCall && selfInServer != null) {
        _levels.refresh(
          _settings.serverUrl,
          current.participantId,
          snapshot.members,
          _settings.listeningLevels,
        );
        if (_liveKit is RealLiveKitAdapter) {
          _liveKit.waitForMemberIdentity =
              selfInServer.actorId != null &&
              _settings.listeningLevels.containsValue(0);
        }
        unawaited(_applyRemoteVolumesToLiveKit());
      }
      if (checkVoice && _readyForAudioFeedback && !_openingMedia) {
        if (_resumeChecks > 0) _resumeChecks--;
        final confirmedMissing =
            _missingVoice && snapshot.voiceConnected == false;
        _missingVoice = snapshot.voiceConnected == false;
        _recovery.cancelProbe();
        if (confirmedMissing) {
          // A control session can outlive its media connection. Renew this
          // exact seat only. A new admission could steal a call from the PC.
          _missingVoice = false;
          await _handleUnexpectedLiveKitDisconnect(
            const LiveKitDisconnectInfo(reasonName: 'mediaAbsent'),
          );
          return;
        }
        if (_missingVoice) {
          Diagnostics.event('voice.reconnect', {
            'phase': 'missing',
            'reason': 'probe',
          }, level: 'warn');
          _recovery.recheck(() {
            if (_currentCall(generation) && _missingVoice) {
              unawaited(refreshRoomState());
            }
          });
        }
      }
      if (selfInServer != null) {
        final nextInviteCode = snapshot.inviteActive
            ? (snapshot.inviteCode ?? current.inviteCode)
            : null;
        final nextInviteLink = snapshot.inviteActive && nextInviteCode != null
            ? (current.inviteCode == nextInviteCode &&
                      current.inviteLink != null
                  ? current.inviteLink
                  : _buildInviteLink(_settings.serverUrl, nextInviteCode))
            : null;
        _session = _session!.copyWith(
          roomName: snapshot.roomName,
          role: selfInServer.role,
          isLocked: snapshot.isLocked,
          isHostMuted: selfInServer.isHostMuted,
          inviteCode: nextInviteCode,
          clearInviteCode: !snapshot.inviteActive,
          inviteLink: nextInviteLink,
          clearInviteLink: !snapshot.inviteActive,
        );
        if (_policy.hostMuted != selfInServer.isHostMuted) {
          await _handleLocalHostMutedChanged(selfInServer.isHostMuted);
        }
      }
      _safeNotify();
    } on ApiException catch (e) {
      if (confirmRecovery) rethrow;
      if (stale() ||
          _session?.participantId != current.participantId ||
          _session?.roomId != current.roomId) {
        return;
      }
      // Android can defer timers while another app is playing. The state
      // endpoint has no grace period; renewal can still validate this seat.
      if (retryRenewal &&
          e.code == ApiErrorCode.unauthorized &&
          !_openingMedia &&
          !_reconnectingSession) {
        await _performBackgroundSessionRenew();
        if (checkVoice &&
            _currentCall(generation) &&
            _session?.sessionToken != current.sessionToken) {
          await _refreshRoomState(probeVoice: true, retryRenewal: false);
        }
        return;
      }
      if (_terminalSessionFailure(e)) {
        Diagnostics.event('voice.disconnect', {
          'code': Diagnostics.code(e),
          'reason': 'verify',
        }, level: 'warn');
        if (e.code == ApiErrorCode.voiceReplaced) _voiceReplaced = true;
        await leaveRoom(notice: e.displayMessage);
      }
    } catch (_) {
      if (confirmRecovery) rethrow;
      // 轮询瞬时失败不中断通话。
    }
  }

  // ==================== 内部事件与重连处理 ====================

  Future<void> _handlePttKeyEvent(PttKeyEvent event) async {
    if (!isInRoom || _policy.inputMode != VoiceInputMode.ptt) {
      return;
    }
    if (event.isErrorSafeMute) {
      _pttReleaseTimer?.cancel();
      _safeMute();
      await _applyMicPolicyToLiveKit();
      await _syncBackgroundAndTray();
      await _broadcastLocalState();
      _errorMessage = event.errorMessage ?? '按键说话监听异常，已自动安全静音防止误开麦';
      _safeNotify();
      return;
    }

    if (event.pressed) {
      _pttReleaseTimer?.cancel();
      _pttDown = true;
      if (!_policy.pttTransmitting) {
        _policy.setPttTransmitting(true);
        await _applyMicPolicyToLiveKit();
        await _broadcastLocalState();
        _safeNotify();
      } else {
        _syncMicFeedback();
      }
    } else {
      _pttDown = false;
      _pttReleaseTimer?.cancel();
      final delayMs = _settings.pttReleaseDelayMs;
      if (delayMs <= 0) {
        _policy.setPttTransmitting(false);
        await _applyMicPolicyToLiveKit();
        await _broadcastLocalState();
        _safeNotify();
      } else {
        _pttReleaseTimer = Timer(Duration(milliseconds: delayMs), () {
          if (_disposed) {
            return;
          }
          _policy.setPttTransmitting(false);
          unawaited(_applyMicPolicyToLiveKit());
          unawaited(_broadcastLocalState());
          _safeNotify();
        });
        _syncMicFeedback();
      }
    }
  }

  Future<void> _handlePlatformLifecycleEvent(CallLifecycleEvent event) async {
    switch (event.type) {
      case CallLifecycleEventType.mediaPlaybackBegan:
      case CallLifecycleEventType.mediaPlaybackEnded:
        if (!isInRoom || _bridge.platformName != 'android') return;
        final playing = event.type == CallLifecycleEventType.mediaPlaybackBegan;
        if (_playingOtherMedia == playing) return;
        // Media playback alone never changes capture, membership, or a
        // user's volume settings. Hard interruptions still silence both ways.
        _playingOtherMedia = playing;
        await _applyRemoteVolumesToLiveKit();
      case CallLifecycleEventType.audioInterruptionBegan:
      case CallLifecycleEventType.phoneCallStarted:
        _androidMediaInterrupted =
            isInRoom &&
            _bridge.platformName == 'android' &&
            event.type == CallLifecycleEventType.audioInterruptionBegan &&
            const {
              'audio_focus_loss',
              'audio_focus_loss_transient',
              'audio_focus_denied',
              'audio_focus_delayed',
            }.contains(event.reason);
        _pttReleaseTimer?.cancel();
        _policy.onSystemInterruptionBegan();
        _channelSounds.silence();
        if (isInRoom) {
          await _applyMicPolicyToLiveKit();
          await _applyRemoteVolumesToLiveKit();
          await _syncBackgroundAndTray();
        }
        _safeNotify();

      case CallLifecycleEventType.audioInterruptionEnded:
      case CallLifecycleEventType.phoneCallEnded:
        _androidMediaInterrupted = false;
        // 关键铁律：中断结束绝不清除 manualMuted！
        _policy.onSystemInterruptionEnded();
        if (isInRoom && event.shouldResumeAudio) {
          await _applyMicPolicyToLiveKit();
          await _applyRemoteVolumesToLiveKit();
          await _syncBackgroundAndTray();
        }
        _safeNotify();

      case CallLifecycleEventType.audioRouteChanged:
        if (_windowsAudio != null && !isInRoom && !_devices.settingsVisible) {
          return;
        }
        // 关键铁律：换耳机/切蓝牙绝不清除 manualMuted！
        _policy.onAudioRouteChanged();
        if (event.activeRoute != null) {
          _devices.route = event.activeRoute!;
        }
        await refreshAudioDevices();
        if (isInRoom) {
          if (_windowsAudio == null) await _applyMicPolicyToLiveKit();
          if (_liveKit case RealLiveKitAdapter media) {
            media.invalidateRemoteLevels();
          }
          await _applyRemoteVolumesToLiveKit();
        }
        _safeNotify();

      case CallLifecycleEventType.audioDeviceLost:
        if (_windowsAudio != null && !isInRoom) {
          if (_devices.settingsVisible) await refreshAudioDevices();
          return;
        }
        // 输入设备丢失自动触发安全静音，防止切到其他麦误开麦。
        _pttReleaseTimer?.cancel();
        _safeMute();
        if (isInRoom) await _applyMicPolicyToLiveKit();
        await refreshAudioDevices();
        if (isInRoom) {
          await _syncBackgroundAndTray();
          await _broadcastLocalState();
          _statusMessage = event.reason ?? '检测到麦克风设备断开，已自动安全静音';
        }
        _safeNotify();

      case CallLifecycleEventType.notificationToggleMute:
        if (isInRoom) {
          await toggleMute();
        }

      case CallLifecycleEventType.notificationToggleDeafen:
        if (isInRoom) {
          await toggleDeafen();
        }

      case CallLifecycleEventType.notificationLeaveRoom:
        if (isInRoom) {
          await leaveRoom(notice: '已从系统通知栏退出房间');
        }

      case CallLifecycleEventType.appEnteredBackground:
      case CallLifecycleEventType.appResumed:
        _background = event.type == CallLifecycleEventType.appEnteredBackground;
        _syncMicFeedback();
        if (isInRoom) {
          if (!_background && _bridge.platformName == 'android') {
            final generation = _audioSession;
            final active = await _bridge.isBackgroundCallActive();
            if (!_currentCall(generation) || _background) return;
            if (active == false && !_policy.interruptedBySystem) {
              await _bridge.startCallBackgroundSession(
                _buildNotificationConfig(),
              );
              if (!_currentCall(generation) || _background) return;
            }
            _resumeChecks = 2;
            if (_readyForAudioFeedback && !_openingMedia) {
              unawaited(refreshRoomState());
            }
          }
          await _syncBackgroundAndTray();
        }
    }
  }

  Future<void> _handleTrayAction(TrayActionType action) async {
    switch (action) {
      case TrayActionType.toggleMute:
        await toggleMute();
      case TrayActionType.toggleDeafen:
        await toggleDeafen();
      case TrayActionType.showWindow:
        break;
      case TrayActionType.quitApp:
        try {
          await leaveRoom().timeout(const Duration(milliseconds: 1500));
        } catch (e) {
          Diagnostics.event('voice.leave', {
            'phase': 'failed',
            'code': Diagnostics.code(e),
          }, level: 'warn');
        } finally {
          await _bridge.finishTrayQuit();
        }
    }
  }

  Future<void> _handleLocalHostMutedChanged(bool hostMuted) async {
    if (_disposed || !isInRoom) return;
    ++_snapshotRequest;
    _policy.setHostMuted(hostMuted);
    if (_session != null) {
      _session = _session!.copyWith(isHostMuted: hostMuted);
    }
    await _applyMicPolicyToLiveKit();
    await _syncBackgroundAndTray();
    if (hostMuted) {
      _statusMessage = '房主已禁止你发言';
    }
    _safeNotify();
  }

  Future<void> _handleLiveKitReconnected(int interruptedMs) async {
    final generation = _audioSession;
    final revision = _disconnectRevision;
    bool stale() =>
        !_currentCall(generation) ||
        revision != _disconnectRevision ||
        _connectionPhase != RoomConnectionPhase.connected;
    if (stale()) return;
    // 关键铁律：LiveKit 内置重连恢复后，严禁自动取消用户的手动静音！
    _policy.onReconnected();
    if (_spaceCall) await refreshRoomState();
    if (stale()) return;
    await _prepareWindowsCall();
    if (stale()) return;
    await _applyMicPolicyToLiveKit();
    if (stale()) return;
    await _applyRemoteVolumesToLiveKit();
    if (stale()) return;
    await _broadcastLocalState();
    if (stale()) return;
    await _syncRecoveryNotification();
    if (stale()) return;
    if (!_spaceCall) unawaited(refreshRoomState());
    Diagnostics.event('voice.reconnect', {
      'phase': 'restored',
      'reason': 'sdk_recover',
      'durationMs': interruptedMs,
    });
    _safeNotify();
  }

  // Let LiveKit handle brief interruptions. Some devices never send a final
  // disconnected event, so repeated "reconnecting" events must not restart
  // this deadline.
  void _watchSdkRecovery() {
    if (_recovery.watchingSdk) return;
    final generation = _audioSession;
    Diagnostics.event('voice.reconnect', {
      'phase': 'start',
      'reason': 'sdk_recover',
    });
    _recovery.watchSdk(() {
      if (!_currentCall(generation) ||
          _reconnectingSession ||
          _connectionPhase != RoomConnectionPhase.reconnecting) {
        return;
      }
      Diagnostics.event('voice.reconnect', {
        'phase': 'stalled',
        'reason': 'sdk_timeout',
        'durationMs': _recovery.interruptedMs,
      }, level: 'warn');
      unawaited(
        _handleUnexpectedLiveKitDisconnect(
          const LiveKitDisconnectInfo(reasonName: 'sdkTimeout'),
        ),
      );
    });
  }

  // Only the server may restore the existing voice identity. A new /voice
  // admission here would evict a newer call on the user's other device.
  bool _terminalSessionFailure(ApiException e) =>
      e.statusCode == 401 ||
      e.statusCode == 403 ||
      switch (e.code) {
        ApiErrorCode.unauthorized ||
        ApiErrorCode.forbiddenHostOnly ||
        ApiErrorCode.participantKicked ||
        ApiErrorCode.voiceReplaced ||
        ApiErrorCode.roomNotFound ||
        ApiErrorCode.roomLocked ||
        ApiErrorCode.inviteInvalidOrRevoked ||
        ApiErrorCode.invalidInput => true,
        _ => false,
      };

  Future<RoomSessionData> _renewSeat(RoomSessionData current) async {
    final renewed = await _api.renewSession(
      serverUrl: _settings.serverUrl,
      sessionToken: current.sessionToken,
      fallbackNickname: current.nickname,
    );
    if (renewed.roomId != current.roomId ||
        renewed.participantId != current.participantId) {
      throw const ApiException(code: ApiErrorCode.unauthorized, message: '');
    }
    return current.copyWith(
      roomName: renewed.roomName,
      role: renewed.role,
      isLocked: renewed.isLocked,
      isHostMuted: renewed.isHostMuted,
      sessionToken: renewed.sessionToken,
      sessionExpiresAt: renewed.sessionExpiresAt,
      livekitUrl: renewed.livekitUrl,
      livekitToken: renewed.livekitToken,
    );
  }

  Future<void> _handleUnexpectedLiveKitDisconnect(
    LiveKitDisconnectInfo info,
  ) async {
    final generation = _audioSession;
    if (!_currentCall(generation)) return;
    final reason = switch (info.reasonName) {
      _ when info.isKicked => 'participant_removed',
      _ when info.isRoomDeleted => 'room_deleted',
      'duplicateIdentity' => 'duplicate_identity',
      'mediaAbsent' => 'media_absent',
      'sdkTimeout' => 'sdk_timeout',
      'micStalled' => 'mic_stalled',
      'directRestored' => 'route',
      'serverShutdown' || 'serverRestart' || 'migration' => 'server_restart',
      'signal' ||
      'signalClose' ||
      'signalLoss' ||
      'signalDisconnected' ||
      'stateMismatch' => 'signal',
      'connectionTimeout' => 'timeout',
      'mediaFailure' => 'mediaFailure',
      _ => 'unknown',
    };
    Diagnostics.event('voice.disconnect', {'reason': reason}, level: 'warn');
    ++_disconnectRevision;
    _stopMicFeedback();
    if (info.reasonName == 'duplicateIdentity') {
      _voiceReplaced = true;
      await leaveRoom(notice: ApiErrorCode.voiceReplaced.friendlyMessage);
      return;
    }
    if (info.isKicked || info.isRoomDeleted) {
      await leaveRoom(notice: info.isKicked ? '你已被房主移出房间' : '房间已关闭');
      return;
    }
    // The initial join and each reconnecting handshake also check the
    // revision before enabling the microphone.
    if (_reconnectingSession || _openingMedia) return;
    ++_snapshotRequest;
    _missingVoice = false;
    _openingMedia = true;
    _channelSounds.suspend();
    _connectionPhase = RoomConnectionPhase.reconnecting;
    _networkMetrics = const NetworkMetricsSnapshot();
    _memberLatency.clear();
    _statusMessage = reason == 'mic_stalled'
        ? '麦克风发送中断，正在重新连接语音…'
        : '网络波动，正在自动重连语音…';
    Diagnostics.event('voice.reconnect', {'phase': 'start', 'reason': reason});
    final sdkWaitMs = _recovery.interruptedMs;
    final elapsed = Stopwatch()..start();
    _recovery.begin(() {
      if (!_currentCall(generation) || !_reconnectingSession) return;
      Diagnostics.event('voice.reconnect', {
        'phase': 'expired',
        'reason': 'timeout',
        'durationMs': elapsed.elapsedMilliseconds,
      }, level: 'warn');
      unawaited(leaveRoom(notice: '语音已断开，网络恢复后请重新加入频道。'));
    });
    _safeNotify();
    if (!_currentCall(generation)) return;
    unawaited(_syncRecoveryNotification());
    if (reason == 'sdk_timeout' ||
        reason == 'media_absent' ||
        reason == 'mic_stalled' ||
        reason == 'route') {
      // We took over a transport that the SDK still thinks is alive. Stop
      // that retry loop before it can publish a stale microphone track.
      await _closeLostTransport();
      if (!_currentCall(generation)) return;
    }
    _scheduleVoiceRetry(
      generation,
      elapsed,
      1,
      sdkWaitMs,
      immediate: reason == 'sdk_timeout',
    );
  }

  Future<void> _closeLostTransport() async {
    try {
      // disconnect() invalidates the adapter generation synchronously.
      await _liveKit.disconnect().timeout(const Duration(seconds: 4));
    } catch (e) {
      Diagnostics.event('voice.reconnect', {
        'phase': 'failed',
        'reason': 'sdk_disconnect',
        'code': Diagnostics.code(e),
      }, level: 'warn');
    }
  }

  Future<void> _syncRecoveryNotification() async {
    try {
      await _syncBackgroundAndTray();
    } catch (e) {
      // OS notification failures must not prevent or restart voice recovery.
      Diagnostics.event('voice.reconnect', {
        'phase': 'failed',
        'code': Diagnostics.code(e),
        'reason': 'notification',
      }, level: 'warn');
    }
  }

  void _scheduleVoiceRetry(
    int generation,
    Stopwatch elapsed,
    int attempt,
    int sdkWaitMs, {
    bool immediate = false,
  }) {
    // The SDK deadline already gave the connection time to recover.
    // Only skip the initial delay, not the backoff after a failed attempt.
    final delay = immediate
        ? Duration.zero
        : CallReconnectCoordinator.backoff(attempt);
    Diagnostics.event('voice.reconnect', {
      'phase': 'retry',
      'attempt': attempt,
      'delayMs': delay.inMilliseconds,
    });
    _recovery.retry(delay, () {
      if (_currentCall(generation) && _reconnectingSession) {
        unawaited(_retryVoice(generation, elapsed, attempt, sdkWaitMs));
      }
    });
  }

  Future<void> _retryVoice(
    int generation,
    Stopwatch elapsed,
    int attempt,
    int sdkWaitMs,
  ) async {
    var stage = 'renew';
    Diagnostics.event('voice.reconnect', {
      'phase': 'attempt',
      'attempt': attempt,
    });
    try {
      final renewed = await _renewSeat(_session!);
      if (!_currentCall(generation)) return;
      _session = renewed;
      Diagnostics.event('voice.reconnect', {
        'phase': 'renewed',
        'attempt': attempt,
      });
      _policy.onReconnected(serverHostMuted: renewed.isHostMuted);
      final ws = TransportSecurityPolicy.validateWebSocketUri(
        renewed.livekitUrl,
      );
      if (ws.uri == null) {
        throw ApiException(
          code: ApiErrorCode.invalidInput,
          message: ws.error ?? TransportSecurityPolicy.publicWsRejectedMessage,
        );
      }

      stage = 'connect';
      await _prepareWindowsCall();
      if (!_currentCall(generation)) return;
      final revision = _disconnectRevision;
      void checkTransport() {
        if (revision != _disconnectRevision) {
          throw StateError('Voice interrupted during recovery');
        }
      }

      await _liveKit
          .connect(
            url: renewed.livekitUrl,
            token: renewed.livekitToken,
            audioProcessing: _settings.audioProcessing,
            initialMicEnabled: false,
            inputDeviceId: _inputId,
            outputDeviceId: _outputId,
          )
          .timeout(const Duration(seconds: 25));
      if (!_currentCall(generation)) return;
      checkTransport();
      stage = 'verify';
      // Do not open the mic if the owner removed us, another device joined,
      // or the state endpoint went offline during the media handshake.
      await _refreshRoomState(confirmRecovery: true);
      if (!_currentCall(generation)) return;
      checkTransport();
      await _applyRemoteVolumesToLiveKit();
      if (!_currentCall(generation)) return;
      checkTransport();
      _openingMedia = false;
      await _applyMicPolicyToLiveKit();
      if (!_currentCall(generation)) return;
      checkTransport();
    } catch (e) {
      if (!_currentCall(generation)) return;
      _openingMedia = true;
      Diagnostics.event('voice.reconnect', {
        'phase': 'failed',
        'attempt': attempt,
        'reason': stage,
        'code': Diagnostics.code(e),
        'durationMs': elapsed.elapsedMilliseconds,
      }, level: 'warn');
      if (e is ApiException && _terminalSessionFailure(e)) {
        if (e.code == ApiErrorCode.voiceReplaced) _voiceReplaced = true;
        await leaveRoom(notice: e.displayMessage);
        return;
      }
      if (stage != 'renew') {
        // Invalidates any late SDK completion, including a timed-out connect.
        await _closeLostTransport();
        if (!_currentCall(generation)) return;
      }
      _statusMessage = '语音还没连上，正在自动重试（已尝试 $attempt 次）…';
      _scheduleVoiceRetry(generation, elapsed, attempt + 1, sdkWaitMs);
      _safeNotify();
      return;
    }
    _recovery.reset();
    _connectionPhase = RoomConnectionPhase.connected;
    _scheduleSessionRenewal(_session!);
    _startRoomStatePolling();
    _syncMicFeedback();
    _channelSounds.roster(_liveKitRemotes.keys, audible: false);
    _statusMessage = '网络已恢复并重新接入语音房';
    Diagnostics.event('voice.reconnect', {
      'phase': 'restored',
      'attempt': attempt,
      'elapsedMs': sdkWaitMs + elapsed.elapsedMilliseconds,
      'durationMs': elapsed.elapsedMilliseconds,
    });
    if (_bridge.supportsAudioOutputRouteSwitch) {
      unawaited(refreshAudioDevices());
    }
    _safeNotify();
    await _broadcastLocalState();
    if (_currentCall(generation)) await _syncRecoveryNotification();
  }

  void _handleIncomingDataMessage(LiveKitDataMessage msg) {
    final current = _session;
    if (current == null) {
      return;
    }
    if (msg.topic == MemberLatency.topic) {
      if (_readyForAudioFeedback &&
          msg.senderIdentity != current.participantId &&
          _liveKitRemotes.containsKey(msg.senderIdentity)) {
        _memberLatency.receive(msg.senderIdentity, msg.data);
      }
      return;
    }
    if (msg.topic == ChatMessage.topic) {
      final parsed = ChatMessage.tryDecodeBytes(
        msg.data,
        localParticipantId: current.participantId,
      );
      if (parsed != null) {
        _appendChatMessage(parsed);
        _safeNotify();
      }
      return;
    }
    if (msg.topic == MemberStateSyncPayload.topic) {
      final state = MemberStateSyncPayload.tryDecodeBytes(msg.data);
      if (state != null &&
          state.senderId == msg.senderIdentity &&
          state.senderId != current.participantId &&
          _liveKitRemotes.containsKey(msg.senderIdentity)) {
        final previous = _remotePeerStates[state.senderId];
        _remotePeerStates[state.senderId] = state;
        if (state.micChangedByUser &&
            previous?.muted != state.muted &&
            _readyForAudioFeedback) {
          _channelSounds.microphone(
            peer: msg.senderIdentity,
            muted: state.muted,
            audible: _canPlayChannelSounds,
          );
        }
        _safeNotify();
      }
    }
  }

  void _appendChatMessage(ChatMessage msg) {
    if (_chatMessages.any((m) => m.id == msg.id)) {
      return;
    }
    _chatMessages.add(msg);
    if (_chatMessages.length > ChatMessage.maxMemoryMessages) {
      _chatMessages.removeRange(
        0,
        _chatMessages.length - ChatMessage.maxMemoryMessages,
      );
    }
  }

  Future<void> _recoverMissingMicrophone(MicRecoveryRequest request) async {
    final generation = _audioSession;
    final revision = _micRevision;
    bool eligible() =>
        _currentCall(generation) &&
        _readyForAudioFeedback &&
        !_openingMedia &&
        (inputMode == VoiceInputMode.vad ||
            (request.issue != null && _pttDown)) &&
        isMicActivelyPublishing &&
        (_micPermission == MicPermissionState.granted ||
            _micPermission == MicPermissionState.unsupported);
    if (!eligible() || _recoveringMic != null) return;
    _recoveringMic = generation;
    try {
      // Refresh the selected device first. Disconnection must safe-mute
      // instead of silently capturing from another input.
      if (_windowsAudio != null) await refreshAudioDevices();
      if (!eligible() || revision != _micRevision) return;
      final issue = request.issue;
      if (issue != null) {
        if (_micRepairWindow == null ||
            _micRepairWindow!.elapsed >= const Duration(seconds: 90)) {
          _micRepairs = 0;
          _micRepairWindow = Stopwatch()..start();
        }
        if (_micRepairs >= 2) {
          _microphoneError = '语音仍未发出，请检查麦克风，或退出后重新加入。';
          _safeNotify();
          return;
        }
        if (request.confirm?.call() != true) return;
        _waitingForSender = issue;
        _micRepairs++;
        Diagnostics.event('audio.issue', {
          'phase': 'attempt',
          'reason': issue.name,
          'attempt': _micRepairs,
        }, level: 'warn');
        if (_micRepairs == 2) {
          await _handleUnexpectedLiveKitDisconnect(
            const LiveKitDisconnectInfo(reasonName: 'micStalled'),
          );
          return;
        }
      }
      await _applyMicPolicyToLiveKit(forceRestartTrack: true);
      if (issue != null &&
          eligible() &&
          _microphoneError != null &&
          _micRepairs < 2) {
        _micRepairs = 2;
        await _handleUnexpectedLiveKitDisconnect(
          const LiveKitDisconnectInfo(reasonName: 'micStalled'),
        );
        return;
      }
      if (!_currentCall(generation)) return;
      _safeNotify();
    } finally {
      if (_recoveringMic == generation) _recoveringMic = null;
    }
  }

  Future<void> _applyMicPolicyToLiveKit({
    bool forceRestartTrack = false,
  }) async {
    if (!isInRoom) {
      return;
    }
    final enabled = isMicActivelyPublishing;
    if (!enabled) _waitingForSender = null;
    if (!enabled || forceRestartTrack) {
      _micRunning = false;
      _syncMicFeedback();
    }
    if (enabled && _openingMedia) return;
    final revision = ++_micRevision;
    try {
      await _liveKit.setMicrophoneEnabled(
        enabled,
        audioProcessing: _settings.audioProcessing,
        inputDeviceId: _inputId,
        forceRestartTrack:
            forceRestartTrack ||
            (!enabled &&
                _bridge.platformName == 'android' &&
                _policy.interruptedBySystem),
      );
      if (!_disposed && revision == _micRevision && isInRoom) {
        _microphoneError = null;
        _micRunning = enabled;
        _syncMicFeedback();
      }
    } catch (_) {
      if (_disposed || revision != _micRevision || !isInRoom) return;
      _micRunning = false;
      _syncMicFeedback();
      _microphoneError = enabled
          ? '麦克风设置未能应用，请检查输入设备后重试。'
          : '未能确认麦克风已静音，请先离开语音。';
      _safeNotify();
    }
  }

  Future<void> _applyRemoteVolumesToLiveKit() async {
    if (!isInRoom) {
      return;
    }
    if (_liveKit is RealLiveKitAdapter) {
      _liveKit.autoBalanceTeammates = _settings.autoBalanceTeammates;
    }
    await _liveKit.applyRemoteVolumes(
      participantVolumes: _playingOtherMedia
          ? {
              for (final id in {
                ..._memberVolumes.keys,
                ..._liveKitRemotes.keys,
              })
                id: (_memberVolumes[id] ?? 1.0) * .8,
            }
          : _memberVolumes,
      deafened: _policy.shouldSilenceRemoteAudio,
    );
  }

  Future<void> _broadcastLocalState({bool micChangedByUser = false}) async {
    final current = _session;
    if (current == null || _connectionPhase != RoomConnectionPhase.connected) {
      return;
    }
    final payload = MemberStateSyncPayload(
      senderId: current.participantId,
      micChangedByUser: micChangedByUser,
      muted: !isMicActivelyPublishing,
      deafened: _policy.deafened,
      inputMode: _policy.inputMode,
    );
    try {
      await _liveKit.publishData(
        topic: MemberStateSyncPayload.topic,
        payload: payload.encodeBytes(),
        reliable: true,
      );
    } catch (error) {
      Diagnostics.issue('memberState', error);
    }
  }

  Future<void> _configureGlobalPttIfSupported() async {
    if (!supportsPushToTalk || !_bridge.supportsGlobalPtt) {
      return;
    }
    await _bridge.configureGlobalPtt(
      enabled: isInRoom && _policy.inputMode == VoiceInputMode.ptt,
      binding: _settings.pttKeyBinding,
    );
  }

  CallSessionNotificationConfig _buildNotificationConfig() {
    final current = _session;
    final statusText = switch (_connectionPhase) {
      _ when _openingMedia && !_reconnectingSession => '正在连接...',
      RoomConnectionPhase.connected when _policy.interruptedBySystem =>
        '通话声音已暂停，仍在频道',
      RoomConnectionPhase.connected =>
        _policy.deafened
            ? '已闭耳'
            : (_policy.manualMuted || _policy.hostMuted ? '已静音' : '语音通话中'),
      RoomConnectionPhase.reconnecting => '正在重连...',
      RoomConnectionPhase.connecting => '正在连接...',
      _ => '通话已断开',
    };
    return CallSessionNotificationConfig(
      roomName: current?.roomName ?? '托梦小队',
      statusText: statusText,
      isMuted: _policy.manualMuted || _policy.hostMuted,
      isDeafened: _policy.deafened,
      memberCount: members.isEmpty ? 1 : members.length,
    );
  }

  Future<void> _syncBackgroundAndTray() async {
    if (isInRoom) {
      await _bridge.updateCallBackgroundSession(_buildNotificationConfig());
    }
    await _syncDesktopTray();
  }

  Future<void> _syncDesktopTray() async {
    if (!_bridge.supportsTray) {
      return;
    }
    await _bridge.syncTrayState(
      inRoom: isInRoom,
      isMuted: _policy.manualMuted || _policy.hostMuted,
      isDeafened: _policy.deafened,
      roomName: _session?.roomName,
    );
  }

  void _scheduleSessionRenewal(RoomSessionData session) {
    _recovery.renew(
      session.sessionExpiresAt,
      () => unawaited(_performBackgroundSessionRenew()),
    );
  }

  Future<void> _performBackgroundSessionRenew() =>
      _recovery.refresh(_audioSession, _refreshBackgroundGrant);

  Future<void> _refreshBackgroundGrant() async {
    final current = _session;
    final generation = _audioSession;
    final revision = _disconnectRevision;
    if (current == null ||
        _disposed ||
        _reconnectingSession ||
        _settings.serverUrl.isEmpty) {
      return;
    }
    _recovery.cancelRenewal();
    bool stale() =>
        !_currentCall(generation) ||
        _reconnectingSession ||
        revision != _disconnectRevision ||
        _session?.sessionToken != current.sessionToken;
    try {
      final renewed = await _renewSeat(current);
      if (stale()) return;
      // An in-flight renewal can predate a new hard mute from LiveKit.
      // Only a live permission event or a fresh state poll may lift it.
      _session = renewed.copyWith(
        isHostMuted: renewed.isHostMuted || _policy.hostMuted,
      );
      _scheduleSessionRenewal(_session!);
      if (renewed.isHostMuted && !_policy.hostMuted) {
        await _handleLocalHostMutedChanged(true);
      }
      return;
    } on ApiException catch (e) {
      if (stale()) return;
      if (_terminalSessionFailure(e)) {
        Diagnostics.event('voice.disconnect', {
          'code': Diagnostics.code(e),
          'reason': 'renew',
        }, level: 'warn');
        if (e.code == ApiErrorCode.voiceReplaced) _voiceReplaced = true;
        await leaveRoom(notice: e.displayMessage);
        return;
      }
    } catch (_) {
      // A one-shot timer must be rearmed even after a transient failure.
    }
    if (stale()) return;
    _recovery.renewAfter(const Duration(seconds: 10), () {
      if (!stale()) unawaited(_performBackgroundSessionRenew());
    });
  }

  bool _spaceUpdatesActive = false;
  void setSpaceUpdates(bool active) {
    if (_spaceUpdatesActive == active || _disposed) return;
    _spaceUpdatesActive = active;
    if (isSpaceCall && _recovery.polling) _startRoomStatePolling();
  }

  void _startRoomStatePolling() {
    _recovery.poll(_spaceUpdatesActive && _spaceCall, () {
      if (!_disposed && isInRoom) {
        unawaited(_refreshRoomState(probeVoice: true));
      }
    });
  }

  void _cancelTimers() {
    _recovery.reset();
    _resumeChecks = 0;
    _missingVoice = false;
    _pttReleaseTimer?.cancel();
    _pttReleaseTimer = null;
  }

  String _buildInviteLink(String serverUrl, String code) {
    final encodedServer = Uri.encodeQueryComponent(serverUrl);
    final encodedCode = Uri.encodeQueryComponent(code);
    return 'tuomeng://join?server=$encodedServer&code=$encodedCode';
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _memberLatency.clear();
    _stopMicFeedback();
    _playback.dispose();
    _watchDevices();
    if (_gainSave?.isActive ?? false) {
      _gainSave?.cancel();
      unawaited(_profileStore.save(_settings));
    }
    _channelSounds.dispose();
    microphoneLevel.dispose();
    _cancelTimers();
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
    unawaited(_liveKit.dispose());
    _api.close();
    super.dispose();
  }
}
