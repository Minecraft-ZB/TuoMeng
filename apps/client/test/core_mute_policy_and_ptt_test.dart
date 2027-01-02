import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/microphone_flow.dart';
import 'package:tuomeng/core/mic_policy.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
import 'package:tuomeng/platform/playback_suppression.dart';
import 'package:tuomeng/platform/windows_audio.dart';
import 'package:tuomeng/platform/windows_platform.dart';

class _ControllableBridge extends FallbackPlatformBridge {
  _ControllableBridge() : super(profileId: 'test-mute');

  final StreamController<CallLifecycleEvent> lifecycleCtrl =
      StreamController<CallLifecycleEvent>.broadcast();
  final StreamController<PttKeyEvent> pttCtrl =
      StreamController<PttKeyEvent>.broadcast();

  @override
  bool get supportsGlobalPtt => true;

  @override
  bool get supportsAudioOutputRouteSwitch => true;

  @override
  bool get supportsExplicitAudioDeviceSelection => true;

  @override
  Stream<CallLifecycleEvent> get lifecycleEvents => lifecycleCtrl.stream;

  @override
  Stream<PttKeyEvent> get pttEvents => pttCtrl.stream;

  @override
  Future<bool> setAudioOutputRoute(AudioOutputRoute route) async => true;

  @override
  Future<bool> selectAudioInputDevice(String deviceId) async => true;

  @override
  Future<void> dispose() async {
    await lifecycleCtrl.close();
    await pttCtrl.close();
    await super.dispose();
  }
}

class _MobileBridge extends _ControllableBridge {
  _MobileBridge(this.platformName);
  bool focusGranted = false;
  bool running = false;
  int starts = 0;

  @override
  Future<bool> resumeCallAudio() async => focusGranted;

  @override
  Future<bool> isBackgroundCallActive() async => running;

  @override
  Future<void> startCallBackgroundSession(CallSessionNotificationConfig config) async {
    starts++;
    running = true;
  }

  void send(CallLifecycleEventType type, [String? reason]) {
    lifecycleCtrl.add(CallLifecycleEvent(
      type: type, reason: reason, timestamp: DateTime.now(),
    ));
  }

  @override
  final String platformName;

  @override
  bool get supportsGlobalPtt => false;
}

class _RouteBridge extends _MobileBridge {
  _RouteBridge() : super('android');
  AudioOutputRoute current = AudioOutputRoute.earpiece;
  bool accept = true;
  int switches = 0;
  Completer<bool>? delayed;

  @override
  Future<bool> setAudioOutputRoute(AudioOutputRoute route) async {
    switches++;
    return delayed == null ? accept : await delayed!.future;
  }

  @override
  Future<AudioOutputRoute> getCurrentAudioOutputRoute() async => current;
}

class _WindowsBridge extends _ControllableBridge
    implements WindowsAudioControls {
  @override
  String get platformName => 'windows';

  @override
  bool get supportsAudioOutputRouteSwitch => false;

  final inputs = <String>['mic-a', 'mic-b', 'mic-c'];
  final outputs = <String>['out-a', 'out-b', 'out-c'];
  String defaultInput = 'mic-b';
  String defaultOutput = 'out-b';
  final inputSelections = <String>[];
  final outputSelections = <String>[];
  final gains = <int>[];
  int enumerations = 0;
  bool watching = false;

  @override
  void watchDefaultDevices(bool enabled) => watching = enabled;

  @override
  Future<bool> setMicrophoneGain(int percent) async {
    gains.add(percent);
    return true;
  }

  @override
  Future<List<PlatformAudioDevice>> listAudioDevices() async {
    enumerations++;
    // 同名设备，系统默认项也不排在首位。必须按 ID 选择。
    return [
      for (final id in inputs)
        PlatformAudioDevice(
          id: id,
          label: 'USB Microphone',
          kind: AudioDeviceKind.input,
          isDefault: id == defaultInput,
          isActive: id == inputSelections.lastOrNull,
        ),
      for (final id in outputs)
        PlatformAudioDevice(
          id: id,
          label: 'Speaker',
          kind: AudioDeviceKind.output,
          isDefault: id == defaultOutput,
          isActive: id == outputSelections.lastOrNull,
        ),
    ];
  }

  @override
  Future<bool> selectAudioInputDevice(String deviceId) async {
    inputSelections.add(deviceId);
    return inputs.contains(deviceId);
  }

  @override
  Future<bool> selectAudioOutputDevice(String deviceId) async {
    outputSelections.add(deviceId);
    return outputs.contains(deviceId);
  }

  Future<void> notifyDevices({
    CallLifecycleEventType type = CallLifecycleEventType.audioRouteChanged,
  }) async {
    lifecycleCtrl.add(CallLifecycleEvent(type: type, timestamp: DateTime.now()));
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeLiveKitAdapter implements LiveKitAdapter, MicrophoneHealthSource {
  final recovery = StreamController<MicRecoveryRequest>.broadcast();
  final initialMics = <bool>[];
  final connectedTokens = <String>[];
  final micUpdates = <({bool enabled, bool forced})>[];
  Future<void> Function()? duringConnect;

  @override
  Stream<MicRecoveryRequest> get microphoneRecoveryStream => recovery.stream;

  final StreamController<Set<String>> speakers =
      StreamController<Set<String>>.broadcast();
  final StreamController<List<LiveKitRemoteParticipantSnapshot>> remotes =
      StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();
  final StreamController<LiveKitDataMessage> data =
      StreamController<LiveKitDataMessage>.broadcast();
  final StreamController<NetworkMetricsSnapshot> metrics =
      StreamController<NetworkMetricsSnapshot>.broadcast();
  final StreamController<bool> hostMuted = StreamController<bool>.broadcast();
  final StreamController<RoomConnectionPhase> phase =
      StreamController<RoomConnectionPhase>.broadcast();
  final StreamController<LiveKitDisconnectInfo> disconnected =
      StreamController<LiveKitDisconnectInfo>.broadcast();

  final List<bool> micEnabledHistory = <bool>[];
  String? connectedInput;
  String? connectedOutput;
  AudioProcessingSettings? appliedAudio;
  bool failMicrophone = false;
  bool lastDeafened = false;
  Map<String, double> lastVolumes = <String, double>{};

  @override
  Stream<Set<String>> get activeSpeakersStream => speakers.stream;

  @override
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream =>
      remotes.stream;

  @override
  Stream<LiveKitDataMessage> get dataMessagesStream => data.stream;

  @override
  Stream<NetworkMetricsSnapshot> get networkMetricsStream => metrics.stream;

  @override
  Stream<bool> get localHostMutedStream => hostMuted.stream;

  @override
  Stream<RoomConnectionPhase> get connectionPhaseStream => phase.stream;

  @override
  Stream<LiveKitDisconnectInfo> get disconnectedStream => disconnected.stream;

  @override
  Future<void> connect({
    required String url,
    required String token,
    required AudioProcessingSettings audioProcessing,
    required bool initialMicEnabled,
    String? inputDeviceId,
    String? outputDeviceId,
  }) async {
    connectedInput = inputDeviceId;
    connectedOutput = outputDeviceId;
    connectedTokens.add(token);
    initialMics.add(initialMicEnabled);
    micEnabledHistory.add(initialMicEnabled);
    await duringConnect?.call();
    phase.add(RoomConnectionPhase.connected);
  }

  @override
  Future<void> setMicrophoneEnabled(
    bool enabled, {
    required AudioProcessingSettings audioProcessing,
    String? inputDeviceId,
    bool forceRestartTrack = false,
  }) async {
    micEnabledHistory.add(enabled);
    micUpdates.add((enabled: enabled, forced: forceRestartTrack));
    if (failMicrophone) throw StateError('test microphone unavailable');
    if (enabled) appliedAudio = audioProcessing;
  }

  @override
  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  }) async {
    lastVolumes = Map<String, double>.from(participantVolumes);
    lastDeafened = deafened;
  }

  @override
  Future<void> publishData({
    required String topic,
    required List<int> payload,
    bool reliable = true,
  }) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await speakers.close();
    await remotes.close();
    await data.close();
    await metrics.close();
    await hostMuted.close();
    await phase.close();
    await disconnected.close();
    await recovery.close();
  }
}

void main() {
  group('VoiceAudioPolicy invariant (manual mute highest priority)', () {
    test('manual mute NEVER auto-unmutes after reconnect, call interruption, route change, or un-deafen', () {
      final policy = VoiceAudioPolicy();
      expect(policy.shouldPublishMicrophone, isTrue);

      policy.setManualMuted(true);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 1. 断网重连
      policy.onReconnected(serverHostMuted: false);
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 2. 来电/系统音频中断后恢复
      policy.onSystemInterruptionBegan();
      expect(policy.shouldPublishMicrophone, isFalse);
      policy.onSystemInterruptionEnded();
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 3. 蓝牙/有线耳机切换
      policy.onAudioRouteChanged();
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 4. 开启闭耳后再取消闭耳
      policy.setDeafened(true);
      expect(policy.shouldSilenceRemoteAudio, isTrue);
      policy.setDeafened(false);
      expect(policy.shouldSilenceRemoteAudio, isFalse);
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 5. 切 PTT 并按下说话键，仍因手动静音禁止开麦
      policy.setInputMode(VoiceInputMode.ptt);
      policy.setPttTransmitting(true);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 6. 仅当用户主动取消静音才允许开麦
      policy.setInputMode(VoiceInputMode.vad);
      policy.setManualMuted(false);
      expect(policy.shouldPublishMicrophone, isTrue);
    });
  });

  group('VoiceRoomController manual-mute regression, PTT tail & chat cap', () {
    Future<({
      VoiceRoomController controller,
      _ControllableBridge bridge,
      _FakeLiveKitAdapter liveKit,
    })> createJoinedController({
      int pttDelayMs = 180,
      _ControllableBridge? platform,
      InMemoryProfileStore? profile,
      _FakeLiveKitAdapter? adapter,
      Future<void> Function()? onRenew,
      String? renewError,
      bool Function()? stateUnavailable,
      bool Function()? takenOver,
      bool Function()? hostMuted,
      bool? Function()? mediaCheck,
      bool Function()? expired,
      int lifetime = 900,
      Future<void> Function()? onLeave,
      String? replacedAt,
      Future<void> Function(VoiceRoomController)? beforeJoin,
    }) async {
      final bridge = platform ?? _ControllableBridge();
      final liveKit = adapter ?? _FakeLiveKitAdapter();
      final store = profile ?? InMemoryProfileStore(
        UserProfileSettings(
          clientId: 'client-1',
          serverUrl: 'http://127.0.0.1:8780',
          nickname: '张三',
          pttReleaseDelayMs: pttDelayMs,
        ),
      );
      final mockHttp = MockClient((request) async {
        http.Response jsonResp(Object payload, int status) => http.Response.bytes(
              utf8.encode(jsonEncode(payload)),
              status,
              headers: const <String, String>{
                'content-type': 'application/json; charset=utf-8',
              },
            );
        if (request.url.path == '/api/v1/rooms') {
          return jsonResp(
            <String, Object?>{
              'roomId': 'rm_test',
              'roomName': '开黑测试房',
              'inviteCode': 'TM-TEST-0001',
              'inviteLink': 'tuomeng://join?server=http%3A%2F%2F127.0.0.1%3A8780&code=TM-TEST-0001',
              'participantId': 'p_self',
              'nickname': '张三',
              'role': 'host',
              'isLocked': false,
              'isHostMuted': false,
              'sessionToken': 'tok_1',
              'sessionExpiresAt': DateTime.now().toUtc().add(Duration(seconds: lifetime)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_1',
            },
            201,
          );
        }
        if (replacedAt != null && request.url.path.endsWith('/$replacedAt')) {
          return jsonResp({'error': {'code':'VOICE_REPLACED','message': '另一台设备已加入语音'}},409);
        }
        if (request.url.path == '/api/v1/sessions/renew') {
          await onRenew?.call();
          if (renewError != null) {
            return jsonResp({'error': {'code': renewError, 'message': '已拒绝'}}, 409);
          }
          final second = request.headers['Authorization']?.startsWith('Bearer tok_next') == true;
          return jsonResp(
            <String, Object?>{
              'roomId': second ? 'rm_next' : 'rm_test',
              'roomName': '开黑测试房',
              'participantId': second ? 'p_next' : 'p_self',
              'role': 'host',
              'isLocked': false,
              'isHostMuted': false,
              'sessionToken': second ? 'tok_next_2' : 'tok_2',
              'sessionExpiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_2',
            },
            200,
          );
        }
        if (request.url.path.endsWith('/state')) {
          if (takenOver?.call() == true) {
            return jsonResp({'error': {'code': 'VOICE_REPLACED', 'message': '另一台设备已加入'}}, 409);
          }
          if (stateUnavailable?.call() == true) {
            return jsonResp({'error': {'code': 'INTERNAL_ERROR', 'message': '稍后重试'}}, 503);
          }
          if (expired?.call() == true) {
            return jsonResp({'error': {'code':'UNAUTHORIZED','message':'已过期'}}, 401);
          }
          final second = request.url.path.endsWith('/rm_next/state');
          return jsonResp(
            <String, Object?>{
              if (request.url.queryParameters['checkVoice'] == '1')
                'voiceConnected': mediaCheck?.call(),
              'roomId': second ? 'rm_next' : 'rm_test',
              'roomName': second ? '新房间' : '开黑测试房',
              'isLocked': false,
              'inviteActive': true,
              'inviteCode': 'TM-TEST-0001',
              'members': <Map<String, Object?>>[
                <String, Object?>{
                  'participantId': second ? 'p_next' : 'p_self',
                  'nickname': '张三',
                  'role': 'host',
                  'isHostMuted': hostMuted?.call() ?? false,
                },
              ],
            },
            200,
          );
        }
        if (request.url.path.endsWith('/leave')) await onLeave?.call();
        return jsonResp(const <String, Object?>{'ok': true}, 200);
      });

      final controller = VoiceRoomController(
        platformBridge: bridge,
        profileStore: store,
        apiClient: TuoMengApiClient(httpClient: mockHttp),
        liveKitAdapter: liveKit,
      );
      await controller.initialize();
      await beforeJoin?.call(controller);
      final ok = await controller.createRoom(
        serverUrl: 'http://127.0.0.1:8780',
        nickname: '张三',
        roomName: '开黑测试房',
      );
      expect(ok, isTrue);
      return (controller: controller, bridge: bridge, liveKit: liveKit);
    }

    test('phone output needs confirmation, preserves mute and drops late replies', () async {
      final bridge = _RouteBridge();
      final env = await createJoinedController(platform: bridge);
      final room = env.controller;
      addTearDown(() async {
        room.dispose();
        await bridge.dispose();
      });
      await room.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      bridge.accept = false;
      await room.selectAudioOutputRoute(AudioOutputRoute.speaker);
      expect(room.currentOutputRoute, AudioOutputRoute.earpiece);
      expect(room.settings.preferredOutputRoute, AudioOutputRoute.unknown);
      bridge.accept = true;
      final switching = room.selectAudioOutputRoute(AudioOutputRoute.speaker);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(room.currentOutputRoute, AudioOutputRoute.earpiece);
      expect(room.switchingOutput, isTrue);
      await room.selectAudioOutputRoute(AudioOutputRoute.earpiece);
      expect(bridge.switches, 2);
      bridge.current = AudioOutputRoute.speaker;
      await switching;
      expect(room.currentOutputRoute, AudioOutputRoute.speaker);
      expect(room.isManualMuted, isTrue);
      expect(env.liveKit.micEnabledHistory.contains(true), isFalse);
      bridge.delayed = Completer<bool>();
      final late = room.selectAudioOutputRoute(AudioOutputRoute.earpiece);
      await room.leaveRoom();
      bridge.current = AudioOutputRoute.earpiece;
      bridge.delayed!.complete(true);
      await late;
      expect(room.switchingOutput, isFalse);
      expect(room.settings.preferredOutputRoute, AudioOutputRoute.speaker);
    });

    Future<({
      VoiceRoomController controller,
      _WindowsBridge bridge,
      _FakeLiveKitAdapter liveKit,
      InMemoryProfileStore profile,
    })> joinWindows({
      String? fixedInput,
      String? fixedOutput,
      int? gainBeforeJoin,
    }) async {
      final bridge = _WindowsBridge();
      final profile = InMemoryProfileStore(
        UserProfileSettings(
          clientId: 'windows-audio-test',
          selectedInputDeviceId: fixedInput,
          selectedOutputDeviceId: fixedOutput,
        ),
      );
      final env = await createJoinedController(
        platform: bridge,
        profile: profile,
        beforeJoin: (controller) async {
          addTearDown(() async {
            controller.dispose();
            await bridge.dispose();
          });
          expect(controller.settings.microphoneGainPercent, 100);
          if (gainBeforeJoin != null) {
            await controller.setMicrophoneGainPercent(gainBeforeJoin);
          }
          expect(bridge.enumerations, 0);
          expect(bridge.inputSelections, isEmpty);
          expect(bridge.outputSelections, isEmpty);
          expect(bridge.gains, isEmpty);
          expect(bridge.watching, isFalse);
        },
      );
      return (
        controller: env.controller,
        bridge: bridge,
        liveKit: env.liveKit,
        profile: profile,
      );
    }

    test('old echo cancellation is used only as the initial playback preference', () {
      final old = UserProfileSettings.fromJson({
        'audioProcessing': {'echoCancellation': false},
      }, fallbackClientId: 'test');
      expect(old.playbackSuppressionEnabled, isFalse);
      expect(old.copyWith(audioProcessing: const AudioProcessingSettings()).playbackSuppressionEnabled, isFalse);
      final saved = old.copyWith(playbackSuppressionEnabled: true);
      final fresh = UserProfileSettings.fromJson(saved.toJson(), fallbackClientId: 'test');
      expect(fresh.audioProcessing.echoCancellation, isFalse);
      expect(fresh.playbackSuppressionEnabled, isTrue);
      expect(fresh.playbackMode, PlaybackMode.auto);
      final unknown = UserProfileSettings.fromJson(
        {'playbackMode': 'future-device'}, fallbackClientId: 'test',
      );
      expect(unknown.playbackMode, PlaybackMode.auto);
    });

    test('mode follows output changes but never reopens a muted microphone', () async {
      final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
      const channel = MethodChannel('tuomeng/windows_audio');
      final modes = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'playbackSuppressionInfo') {
          if (modes.last == 'headphones') {
            return {'mode': 'headphones', 'state': 'headphones'};
          }
          return {'mode': 'bluetooth', 'state': 'matched', 'delayMs': 270};
        }
        modes.add(call.arguments['enabled'] ? call.arguments['mode'] as String : 'off');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final env = await joinWindows();
      final room = env.controller;
      await Future<void>.delayed(Duration.zero);
      expect(modes, ['auto']);
      expect(room.playbackReport.value.delayMs, 270);
      expect(room.settings.playbackMode, PlaybackMode.auto);
      final starts = env.liveKit.micUpdates.length;
      await room.setPlaybackSuppression(true, mode: PlaybackMode.headphones);
      await Future<void>.delayed(Duration.zero);
      expect(modes.last, 'headphones');
      expect(room.playbackReport.value.state, PlaybackState.headphones);
      expect(room.playbackReport.value.delayMs, isNull);
      expect(env.liveKit.micUpdates, hasLength(starts));
      expect(env.liveKit.appliedAudio?.echoCancellation, isTrue);
      await room.toggleMute();
      expect(modes.last, 'off');
      await room.setPlaybackSuppression(true, mode: PlaybackMode.bluetooth);
      await room.setPlaybackSuppression(false);
      await room.setPlaybackSuppression(true);
      final restored = UserProfileSettings.fromJson(
        (await env.profile.load()).toJson(), fallbackClientId: 'test',
      );
      expect(restored.playbackMode, PlaybackMode.bluetooth);
      expect(restored.audioProcessing.autoGainControl, isTrue);
      expect(modes, ['auto', 'headphones', 'off']);
      expect(env.liveKit.micEnabledHistory.last, isFalse);
      await room.toggleMute();
      expect(modes.last, 'bluetooth');
      await room.selectInputDevice('mic-c');
      expect(modes.sublist(modes.length - 2), ['off', 'bluetooth']);
      await room.selectOutputDevice('out-a');
      expect(modes.last, 'auto'); // a new output must not inherit a Bluetooth override
      await room.selectOutputDevice('out-b');
      expect(modes.last, 'bluetooth');
      await room.leaveRoom();
      expect(room.playbackReport.value.state, PlaybackState.off);
      expect(room.playbackReport.value.delayMs, isNull);
    });

    test('Windows playback reference follows actual mic, deafen, PTT, reconnect and leave', () async {
      final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
      const channel = MethodChannel('tuomeng/windows_audio');
      final requests = <bool>[];
      final first = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'playbackSuppressionInfo') {
          return {'state': 'waiting', 'mode': 'speaker'};
        }
        expect(call.method, 'setPlaybackSuppression');
        expect(
          call.arguments['outputDeviceId'],
          call.arguments['enabled'] == true ? 'out-b' : null,
        );
        requests.add(call.arguments['enabled'] as bool);
        if (requests.length == 1) return first.future;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final env = await joinWindows();
      final room = env.controller;
      expect(requests, [true]);
      await room.toggleMute();
      expect(requests, [true, false]);
      first.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(room.playbackReport.value.state, PlaybackState.off);
      await room.toggleMute();
      await Future<void>.delayed(Duration.zero);
      expect(room.playbackReport.value.state, PlaybackState.waiting);
      await room.toggleDeafen();
      expect(requests.last, isFalse);
      await room.toggleDeafen();
      expect(requests.last, isTrue);
      await room.setInputMode(VoiceInputMode.ptt);
      expect(requests.last, isFalse);
      await room.setManualPttHeld(true);
      expect(requests.last, isTrue);
      await room.setManualPttHeld(false);
      expect(requests.last, isTrue, reason: 'tail is still being transmitted');
      await Future<void>.delayed(Duration(milliseconds:room.settings.pttReleaseDelayMs+30));
      expect(requests.last, isFalse);
      await room.setInputMode(VoiceInputMode.vad);
      env.liveKit.hostMuted.add(true);
      await Future<void>.delayed(Duration.zero);
      expect(requests.last, isFalse);
      env.liveKit.hostMuted.add(false);
      await Future<void>.delayed(Duration.zero);
      expect(requests.last, isTrue);
      env.liveKit.phase.add(RoomConnectionPhase.reconnecting);
      await Future<void>.delayed(Duration.zero);
      expect(requests.last, isFalse);
      env.liveKit.phase.add(RoomConnectionPhase.connected);
      await Future<void>.delayed(Duration.zero);
      expect(requests.last, isTrue);
      await room.setPlaybackSuppression(false);
      expect(requests.last, isFalse);
      expect((await env.profile.load()).playbackSuppressionEnabled, isFalse);
      await room.setPlaybackSuppression(true);
      expect(requests.last, isTrue);
      await room.leaveRoom();
      expect(requests.last, isFalse);
    });

    test('Windows uses the selected speaker for echo suppression, including fallback and mute', () async {
      final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
      const channel = MethodChannel('tuomeng/windows_audio');
      final endpoints = <String?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'playbackSuppressionInfo') {
          return {'state': 'waiting', 'mode': 'speaker'};
        }
        final id = call.arguments['outputDeviceId'] as String?;
        expect(call.arguments['enabled'], id != null);
        endpoints.add(id);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final env = await joinWindows(fixedOutput: 'out-a');
      env.bridge.defaultOutput = 'out-c';
      await env.bridge.notifyDevices();
      expect(endpoints, ['out-a']);
      env.bridge.outputs.remove('out-a');
      await env.bridge.notifyDevices();
      expect(endpoints, ['out-a', 'out-c']);
      env.bridge.outputs.add('out-a');
      await env.bridge.notifyDevices();
      await env.controller.selectOutputDevice('');
      env.bridge.defaultOutput = 'out-b';
      await env.bridge.notifyDevices();
      expect(endpoints, ['out-a', 'out-c', 'out-a', 'out-c', 'out-b']);
      await env.controller.toggleMute();
      await env.controller.selectOutputDevice('out-a');
      expect(endpoints.last, isNull);
      await env.controller.toggleMute();
      expect(endpoints.last, 'out-a');
      env.bridge.outputs.clear();
      await env.bridge.notifyDevices();
      expect(endpoints.last, isNull);
      expect(env.controller.playbackReport.value.state, PlaybackState.unavailable);
      expect(env.controller.isMicActivelyPublishing, isTrue);
      env.bridge.outputs.add('out-a');
      await env.bridge.notifyDevices();
      expect(endpoints.last, 'out-a');
      await env.controller.leaveRoom();
      expect(endpoints.last, isNull);
    });

    test('unavailable playback reference does not interrupt Windows speech', () async {
      final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
      const channel = MethodChannel('tuomeng/windows_audio');
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final env = await joinWindows();
      await Future<void>.delayed(Duration.zero);
      expect(env.controller.playbackReport.value.state, PlaybackState.unavailable);
      expect(env.controller.isMicActivelyPublishing, isTrue);
      expect(env.liveKit.micEnabledHistory.last, isTrue);
    });

    for (final os in ['android', 'ios']) {
      test('$os old PTT stays muted through restart until explicit unmute', () async {
        final legacy = UserProfileSettings.fromJson(
          {'clientId': 'test-phone', 'inputMode': 'ptt'},
          fallbackClientId: 'unused',
        );
        final profile = InMemoryProfileStore(legacy);
        final first = await createJoinedController(
          platform: _MobileBridge(os),
          profile: profile,
        );
        addTearDown(first.bridge.dispose);
        addTearDown(first.controller.dispose);
        expect(first.controller.supportsPushToTalk, isFalse);
        expect(first.controller.inputMode, VoiceInputMode.vad);
        expect(first.controller.isManualMuted, isTrue);
        await first.controller.setInputMode(VoiceInputMode.ptt);
        await first.controller.setManualPttHeld(true);
        await first.controller.toggleDeafen();
        await first.controller.toggleDeafen();
        expect(first.controller.inputMode, VoiceInputMode.vad);
        expect(first.liveKit.micEnabledHistory, isNot(contains(true)));
        await first.controller.leaveRoom();
        final saved = UserProfileSettings.fromJson(
          (await profile.load()).toJson(),
          fallbackClientId: 'unused',
        );
        expect(saved.inputMode, VoiceInputMode.vad);
        expect(saved.mobileUnmuteRequired, isTrue);

        final restored = InMemoryProfileStore(saved);
        final next = await createJoinedController(
          platform: _MobileBridge(os),
          profile: restored,
        );
        addTearDown(next.bridge.dispose);
        addTearDown(next.controller.dispose);
        expect(next.liveKit.micEnabledHistory, isNot(contains(true)));
        expect(next.controller.isManualMuted, isTrue);
        await next.controller.toggleMute();
        expect(next.liveKit.micEnabledHistory.last, isTrue);
        expect((await restored.load()).mobileUnmuteRequired, isFalse);
        await next.controller.leaveRoom();
      });

      test('$os regular voice profiles keep their existing join behavior', () async {
        final env = await createJoinedController(platform: _MobileBridge(os));
        addTearDown(env.bridge.dispose);
        addTearDown(env.controller.dispose);
        expect(env.controller.isManualMuted, isFalse);
        expect(env.controller.playbackReport.value.state, PlaybackState.off);
        await env.controller.setPlaybackSuppression(true, mode: PlaybackMode.bluetooth);
        expect(env.controller.settings.playbackMode, PlaybackMode.auto);
        expect(env.liveKit.micEnabledHistory.last, isTrue);
        await env.controller.setInputMode(VoiceInputMode.ptt);
        expect(env.controller.inputMode, VoiceInputMode.vad);
        await env.controller.setMemberVolume('peer', 2.5);
        expect(env.liveKit.lastVolumes['peer'], 2);
        await env.controller.toggleDeafen();
        expect(env.liveKit.lastDeafened, isTrue);
        await env.controller.toggleDeafen();
        expect(env.liveKit.lastVolumes['peer'], 2);
        await env.controller.leaveRoom();
      });
    }

    for (final windows in [true, false]) {
      test('${windows ? "Windows" : "Android"}: rapid leave, channel change and restart never publish while muted', () async {
        final profile = InMemoryProfileStore();
        final first = await createJoinedController(
          platform: windows ? _WindowsBridge() : _MobileBridge('android'),
          profile: profile,
        );
        addTearDown(first.bridge.dispose);
        addTearDown(first.controller.dispose);
        final room = first.controller;
        final session = room.session!;
        expect(room.beginLocalTest(), isFalse);
        first.liveKit.micEnabledHistory.clear();
        final muting = room.setManualMuted(true);
        await room.leaveRoom();
        await muting;
        expect(room.isManualMuted, isTrue);
        if (windows) {
          expect(room.beginLocalTest(), isTrue);
          expect(room.beginLocalTest(), isFalse);
          await room.enterSpaceVoice(() async => fail('test admitted a call'));
          expect(room.isInRoom, isFalse);
          room.endLocalTest();
        } else {
          expect(room.beginLocalTest(), isFalse);
        }
        await room.enterSpaceVoice(() async => session);
        expect(first.liveKit.micEnabledHistory, isNot(contains(true)));
        await room.toggleDeafen();
        await room.leaveRoom();
        final saved = UserProfileSettings.fromJson(
          (await profile.load()).toJson(), fallbackClientId: 'unused');
        expect(saved.manualMuted, isTrue);
        expect(saved.deafened, isTrue);
        final restored = InMemoryProfileStore(saved);
        final next = await createJoinedController(
          platform: windows ? _WindowsBridge() : _MobileBridge('android'),
          profile: restored,
        );
        addTearDown(next.bridge.dispose);
        addTearDown(next.controller.dispose);
        expect(next.controller.isDeafened, isTrue);
        await next.controller.toggleDeafen();
        expect(next.liveKit.micEnabledHistory, isNot(contains(true)));
        next.liveKit.failMicrophone = true;
        await next.controller.toggleMute();
        expect(next.controller.isManualMuted, isTrue);
        expect((await restored.load()).manualMuted, isTrue);
        next.liveKit.failMicrophone = false;
        await next.controller.toggleMute();
        expect(next.liveKit.micEnabledHistory.last, isTrue);
        expect((await restored.load()).manualMuted, isFalse);
        await next.controller.leaveRoom();
      });
    }

    test('old or malformed preferences cannot open the microphone', () async {
      for (final value in [null, 'false', 0, true]) {
        final old = UserProfileSettings.fromJson({
          'manualMuted': ?value,
        }, fallbackClientId: 'old');
        expect(old.manualMuted, isTrue);
      }
    });

    test('mute pressed during connection cannot be undone by the join snapshot', () async {
      final adapter = _FakeLiveKitAdapter();
      final started = Completer<void>();
      final release = Completer<void>();
      adapter.duringConnect = () {
        started.complete();
        return release.future;
      };
      late VoiceRoomController controller;
      final joining = createJoinedController(
        adapter: adapter,
        beforeJoin: (room) async {
          controller = room;
          addTearDown(controller.dispose);
        },
      );
      await started.future.timeout(const Duration(seconds: 3));
      final muting = controller.setManualMuted(true);
      await Future<void>.delayed(Duration.zero);
      release.complete();
      final env = await joining;
      addTearDown(env.bridge.dispose);
      await muting;
      expect(adapter.initialMics, [false]);
      expect(adapter.micEnabledHistory, isNot(contains(true)));
      expect(controller.isManualMuted, isTrue);
      expect(controller.isMicActivelyPublishing, isFalse);
    });

    test('live mic starts only after connection and a health event forces track recovery', () async {
      final env = await createJoinedController();
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });
      final adapter = env.liveKit;
      expect(adapter.initialMics, [false]);
      expect(adapter.micUpdates.last.enabled, isTrue);
      adapter.micUpdates.clear();
      adapter.recovery.add(const MicRecoveryRequest.detached());
      await Future<void>.delayed(Duration.zero);
      expect(adapter.micUpdates, contains((enabled: true, forced: true)));
    });

    for(final os in ['windows','android']){
      testWidgets('$os sender stall repairs mic first, renews only on repeated failure and preserves mute',(tester)async{
        int renewed=0;
        final env=await createJoinedController(
          platform:os=='windows'?_WindowsBridge():_MobileBridge('android'),
          onRenew:()async{renewed++;},
        );
        final room=env.controller;
        addTearDown(()async{room.dispose();await env.bridge.dispose();});
        if(room.isManualMuted)await room.setManualMuted(false);
        await tester.pump();
        expect(room.isMicActivelyPublishing,true);
        final adapter=env.liveKit;
        adapter.micUpdates.clear();
        adapter.recovery.add(MicRecoveryRequest.frozen(MicFlowIssue.sender,()=>false));
        await tester.pump();
        expect(adapter.micUpdates.where((r)=>r.forced),isEmpty);
        void failSender()=>adapter.recovery.add(MicRecoveryRequest.frozen(MicFlowIssue.sender,()=>true));
        failSender();
        await tester.pump();
        expect(adapter.micUpdates,contains((enabled:true,forced:true)));
        expect(renewed,0);
        failSender();
        await tester.pump();
        expect(room.connectionPhase,RoomConnectionPhase.reconnecting);
        await room.setManualMuted(true);
        adapter.micEnabledHistory.clear();
        await tester.pump(const Duration(seconds:1));
        expect(renewed,1);
        expect(room.connectionPhase,RoomConnectionPhase.connected);
        expect(adapter.micEnabledHistory,isNot(contains(true)));
        expect(room.isManualMuted,true);
        await room.leaveRoom();
        await tester.pump(const Duration(seconds:4));
      });
    }

    for (final mode in ['manual mute', 'idle PTT', 'deafened', 'host muted']) {
      test('a microphone health event never starts audio during $mode', () async {
        final env = await createJoinedController();
        addTearDown(() async {
          env.controller.dispose();
          await env.bridge.dispose();
        });
        final room = env.controller;
        final adapter = env.liveKit;
        await Future<void>.delayed(Duration.zero);
        switch (mode) {
          case 'manual mute':
            await room.setManualMuted(true);
          case 'idle PTT':
            await room.setInputMode(VoiceInputMode.ptt);
          case 'deafened':
            await room.toggleDeafen();
          case 'host muted':
            adapter.hostMuted.add(true);
            await Future<void>.delayed(Duration.zero);
        }
        expect(room.isMicActivelyPublishing, isFalse);
        adapter.micEnabledHistory.clear();
        adapter.recovery.add(const MicRecoveryRequest.detached());
        adapter.recovery.add(MicRecoveryRequest.frozen(MicFlowIssue.capture,()=>fail('muted repair')));
        await Future<void>.delayed(Duration.zero);
        expect(adapter.micEnabledHistory, isNot(contains(true)));
        expect(room.isMicActivelyPublishing, isFalse);
      });
    }

    test('recovery does not take over a held push-to-talk key', () async {
      final env = await createJoinedController();
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });
      await env.controller.setInputMode(VoiceInputMode.ptt);
      env.bridge.pttCtrl.add(PttKeyEvent(
        pressed: true,
        virtualKeyCode: 0x05,
        timestamp: DateTime.now(),
      ));
      await Future<void>.delayed(Duration.zero);
      expect(env.controller.isPttTransmitting, isTrue);
      env.liveKit.micUpdates.clear();
      env.liveKit.recovery.add(const MicRecoveryRequest.detached());
      await Future<void>.delayed(Duration.zero);
      expect(env.liveKit.micUpdates, isEmpty);
    });

    RoomSessionData nextRoom() => RoomSessionData(
      roomId: 'rm_next',
      roomName: '新房间',
      participantId: 'p_next',
      nickname: '张三',
      role: 'host',
      isLocked: false,
      isHostMuted: false,
      sessionToken: 'tok_next',
      sessionExpiresAt: DateTime.now().toUtc().add(const Duration(minutes: 15)),
      livekitUrl: 'ws://127.0.0.1:7880',
      livekitToken: 'lk_next',
    );

    for (final stage in ['state', 'leave', 'renew']) {
      test('device takeover via $stage stops the older call without renewing it', () async {
        var renewals = 0;
        final env = await createJoinedController(replacedAt: stage, onRenew: () async {renewals++;});
        final room = env.controller;
        addTearDown(() async {
          room.dispose();
          await env.bridge.dispose();
        });
        if (stage == 'state') {
          await room.refreshRoomState();
        } else {
          env.liveKit.disconnected.add(LiveKitDisconnectInfo(
            isKicked: stage == 'leave', reasonName: stage == 'leave' ? 'participantRemoved' : 'signal',
          ));
        }
        await Future<void>.delayed(Duration(milliseconds: stage == 'renew' ? 1200 : 100));
        expect(room.isInRoom, isFalse);
        expect(room.statusMessage, '另一台设备已加入语音');
        expect(renewals, 0);
        expect(env.liveKit.connectedTokens, ['lk_1']);
      });
    }

    test('a terminal removal during reconnect cancels the pending renewal', () async {
      var renewals = 0;
      final env = await createJoinedController(replacedAt: 'leave', onRenew: () async { renewals++; });
      final room = env.controller;
      addTearDown(() async {
        room.dispose();
        await env.bridge.dispose();
      });
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await Future<void>.delayed(Duration.zero);
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(isKicked:true));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(room.isInRoom, isFalse);
      expect(room.voiceReplaced, isTrue);
      expect(room.statusMessage, '另一台设备已加入语音');
      expect(renewals, 0);
    });

    testWidgets('Android media playback keeps voice active, while hard interruptions require focus', (tester) async {
      final bridge = _MobileBridge('android');
      final adapter = _FakeLiveKitAdapter();
      adapter.duringConnect = () async => expect(bridge.running, isTrue);
      final env = await createJoinedController(platform: bridge, adapter: adapter);
      final room = env.controller;
      addTearDown(() async { room.dispose(); await bridge.dispose(); });
      await room.setManualMuted(false);
      await room.setMemberVolume('friend', 1.5);
      await tester.pump();
      expect(room.isMicActivelyPublishing, isTrue);
      adapter.micEnabledHistory.clear();
      bridge.send(CallLifecycleEventType.appEnteredBackground);
      bridge.send(CallLifecycleEventType.mediaPlaybackBegan);
      await tester.pump();
      expect(adapter.lastVolumes['friend'], closeTo(1.2, .001));
      expect(adapter.lastDeafened, isFalse);
      expect(adapter.micEnabledHistory, isEmpty);
      expect(room.isMicActivelyPublishing, isTrue);
      expect(room.isInRoom, isTrue);
      bridge.send(CallLifecycleEventType.mediaPlaybackEnded);
      await tester.pump();
      expect(adapter.lastVolumes['friend'], 1.5);
      await room.setManualMuted(true);
      adapter.micEnabledHistory.clear();
      bridge.send(CallLifecycleEventType.audioInterruptionBegan, 'audio_focus_loss');
      await tester.pump();
      expect(room.canResumeCallAudio, isTrue);
      expect(adapter.lastDeafened, isTrue);
      expect(await room.resumeCallAudio(), isFalse);
      bridge.send(CallLifecycleEventType.appResumed);
      await tester.pump();
      expect(await room.resumeCallAudio(), isFalse);
      bridge.focusGranted = true;
      expect(await room.resumeCallAudio(), isTrue);
      expect(room.isInterruptedBySystem, isTrue);
      bridge.send(CallLifecycleEventType.audioInterruptionEnded, 'audio_focus_regained');
      await tester.pump();
      expect(room.canResumeCallAudio, isFalse);
      expect(adapter.lastDeafened, isFalse);
      bridge.send(CallLifecycleEventType.phoneCallStarted);
      bridge.send(CallLifecycleEventType.mediaPlaybackEnded);
      await tester.pump();
      expect(room.canResumeCallAudio, isFalse);
      expect(await room.resumeCallAudio(), isFalse);
      expect(adapter.lastDeafened, isTrue);
      expect(adapter.micEnabledHistory, isNot(contains(true)));
      expect(adapter.connectedTokens, ['lk_1']);
      expect(bridge.starts, 1);
      await room.leaveRoom();
    });

    for (final status in [false, true, null]) {
      testWidgets('Android foreground rechecks a missing media seat before renewing ($status)', (tester) async {
        final bridge = _MobileBridge('android');
        var probes = 0;
        final env = await createJoinedController(
          platform: bridge,
          mediaCheck: () => ++probes == 1 ? false : status,
        );
        final room = env.controller;
        addTearDown(() async { room.dispose(); await bridge.dispose(); });
        await room.setManualMuted(true);
        env.liveKit.micEnabledHistory.clear();
        bridge.send(CallLifecycleEventType.appEnteredBackground);
        await tester.pump();
        bridge.running = false;
        bridge.send(CallLifecycleEventType.appResumed);
        await tester.pump();
        expect(bridge.starts, 2);
        expect(probes, 1);
        expect(env.liveKit.connectedTokens, ['lk_1']);
        await tester.pump(const Duration(seconds: 1));
        expect(probes, 2);
        await tester.pump(const Duration(seconds: 1));
        expect(env.liveKit.connectedTokens, ['lk_1', if (status == false) 'lk_2']);
        expect(room.isInRoom, isTrue);
        expect(room.isManualMuted, isTrue);
        expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
        await room.leaveRoom();
      });
    }

    testWidgets('Android failed background renewal retries and expired poll can use renewal grace', (tester) async {
      var attempts = 0;
      var expired = false;
      final bridge = _MobileBridge('android');
      final env = await createJoinedController(
        platform: bridge, lifetime: 90,
        expired: () => expired,
        onRenew: () async {
          if (++attempts == 1) throw StateError('offline');
          expired = false;
        },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await bridge.dispose(); });
      bridge.send(CallLifecycleEventType.appEnteredBackground);
      await tester.pump(const Duration(seconds: 30));
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 10));
      expect(attempts, 2);
      expect(room.session?.sessionToken, 'tok_2');
      expired = true;
      bridge.send(CallLifecycleEventType.appResumed);
      await tester.pump();
      expect(attempts, 3);
      expect(room.isInRoom, isTrue);
      expect(env.liveKit.connectedTokens, ['lk_1']);
      await room.leaveRoom();
    });

    testWidgets('a late background renewal cannot override a newer hard mute', (tester) async {
      final release = Completer<void>();
      var renewing = false;
      final env = await createJoinedController(
        lifetime: 90,
        onRenew: () async {
          renewing = true;
          await release.future;
        },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await tester.pump(const Duration(seconds: 30));
      expect(renewing, isTrue);
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.hostMuted.add(true);
      await tester.pump();
      release.complete();
      await tester.pump();
      expect(room.session?.sessionToken, 'tok_2');
      expect(room.session?.isHostMuted, isTrue);
      expect(room.isMicActivelyPublishing, isFalse);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await room.leaveRoom();
    });

    testWidgets('a four-minute outage restores only the original seat, still muted', (tester) async {
      var offline = true;
      var attempts = 0;
      var admissions = 0;
      final env = await createJoinedController(
        platform: _MobileBridge('android'),
        onRenew: () async {
          attempts++;
          if (offline) throw StateError('offline');
        },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await room.leaveRoom();
      await room.enterSpaceVoice(() async {
        admissions++;
        return nextRoom();
      });
      await room.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'serverShutdown'));
      await tester.pump();
      await tester.pump(const Duration(minutes: 4));
      expect(attempts, greaterThan(3));
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      offline = false;
      await tester.pump(const Duration(seconds: 10));
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(room.session?.participantId, 'p_next');
      expect(admissions, 1);
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_next', 'lk_2']);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await tester.pump(const Duration(minutes: 1));
      expect(room.isInRoom, isTrue);
      expect(room.isManualMuted, isTrue);
      await room.leaveRoom();
    });

    for (final code in ['ROOM_NOT_FOUND', 'UNAUTHORIZED', 'PARTICIPANT_KICKED', 'FORBIDDEN_HOST_ONLY']) {
      testWidgets('a rejected renewal stops recovery immediately ($code)', (tester) async {
        var attempts = 0;
        final env = await createJoinedController(
          renewError: code, onRenew: () async { attempts++; },
        );
        final room = env.controller;
        addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
        env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 15));
        expect(attempts, 1);
        expect(room.isInRoom, isFalse);
        expect(env.liveKit.connectedTokens, ['lk_1']);
      });
    }

    for (final platform in ['windows', 'android']) {
      testWidgets('$platform detects a lost media seat in the foreground', (tester) async {
        var probes = 0;
        final env = await createJoinedController(
          platform: _MobileBridge(platform),
          mediaCheck: () => ++probes > 2,
        );
        final room = env.controller;
        addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
        await room.setManualMuted(true);
        env.liveKit.micEnabledHistory.clear();
        await tester.pump(const Duration(seconds: 8));
        expect(probes, 1);
        expect(env.liveKit.connectedTokens, ['lk_1']);
        await tester.pump(const Duration(seconds: 2));
        expect(probes, 2);
        expect(env.liveKit.connectedTokens, ['lk_1', 'lk_2']);
        expect(room.connectionPhase, RoomConnectionPhase.connected);
        expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
        await room.leaveRoom();
      });
    }

    for (final platform in ['windows', 'android']) {
      for (final action in ['restored', 'stuck', 'left']) {
        testWidgets('$platform SDK recovery at six seconds ($action)', (tester) async {
          var renewals = 0;
          final env = await createJoinedController(
            platform: _MobileBridge(platform),
            onRenew: () async { renewals++; },
          );
          final room = env.controller;
          addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
          await room.setManualMuted(true);
          env.liveKit.micEnabledHistory.clear();
          env.liveKit.phase.add(RoomConnectionPhase.reconnecting);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 5100));
          env.liveKit.phase.add(RoomConnectionPhase.reconnecting);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 899));
          expect(renewals, 0);
          expect(env.liveKit.connectedTokens, ['lk_1']);
          if (action == 'restored') {
            env.liveKit.phase.add(RoomConnectionPhase.connected);
            await tester.pump();
          } else if (action == 'left') {
            await room.leaveRoom();
          }
          await tester.pump(const Duration(milliseconds: 1));
          await tester.pump(Duration.zero);
          expect(renewals, action == 'stuck' ? 1 : 0);
          await tester.pump(const Duration(seconds: 22));
          expect(env.liveKit.connectedTokens, ['lk_1', if (action == 'stuck') 'lk_2']);
          expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
          if (action != 'left') {
            expect(room.connectionPhase, RoomConnectionPhase.connected);
            await room.leaveRoom();
          }
        });
      }
    }

    testWidgets('stalled SDK retries immediately once, then backs off', (tester) async {
      var renewals = 0;
      final env = await createJoinedController(
        onRenew: () async {
          if (++renewals == 1) throw StateError('still offline');
        },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await room.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.phase.add(RoomConnectionPhase.reconnecting);
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(Duration.zero);
      expect(renewals, 1);
      env.liveKit.phase.add(RoomConnectionPhase.connected);
      await tester.pump(const Duration(milliseconds: 2999));
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      expect(renewals, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(renewals, 2);
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_2']);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await room.leaveRoom();
    });

    testWidgets('a missing seat that moved to another device is never reclaimed', (tester) async {
      var probes = 0;
      final env = await createJoinedController(
        platform: _MobileBridge('windows'),
        replacedAt: 'renew',
        mediaCheck: () { probes++; return false; },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await tester.pump(const Duration(seconds: 8));
      // Extra roster refreshes must not skip the confirmation delay.
      await room.refreshRoomState();
      await room.refreshRoomState();
      expect(probes, 1);
      await tester.pump(const Duration(seconds: 10));
      expect(probes, 2);
      expect(room.isInRoom, isFalse);
      expect(room.voiceReplaced, isTrue);
      expect(env.liveKit.connectedTokens, ['lk_1']);
    });

    testWidgets('a takeover after renewal prevents the old microphone reopening', (tester) async {
      var replaced = false;
      var attempts = 0;
      final env = await createJoinedController(
        takenOver: () => replaced,
        onRenew: () async { attempts++; },
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await room.leaveRoom();
      await room.enterSpaceVoice(() async => nextRoom());
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.duringConnect = () async { replaced = true; };
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      expect(room.isInRoom, isFalse);
      expect(room.voiceReplaced, isTrue);
      expect(attempts, 1);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
    });

    testWidgets('a stalled media handshake times out without abandoning recovery', (tester) async {
      final env = await createJoinedController();
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await room.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      final stuck = Completer<void>();
      env.liveKit.duringConnect = () => stuck.future;
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 26));
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_2']);
      env.liveKit.duringConnect = null;
      stuck.complete();
      await tester.pump();
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      await tester.pump(const Duration(seconds: 3));
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_2', 'lk_2']);
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await room.leaveRoom();
    });

    testWidgets('a second disconnect while connecting cannot mark a dead call restored', (tester) async {
      final env = await createJoinedController();
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.duringConnect = () async {
        env.liveKit.duringConnect = null;
        env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      };
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await tester.pump(const Duration(seconds: 3));
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_2', 'lk_2']);
      expect(env.liveKit.micEnabledHistory.last, isTrue);
      await room.leaveRoom();
    });

    testWidgets('mic stays closed until recovery checks server permissions', (tester) async {
      var unavailable = false;
      var muted = false;
      final env = await createJoinedController(
        stateUnavailable: () => unavailable, hostMuted: () => muted,
      );
      final room = env.controller;
      addTearDown(() async { room.dispose(); await env.bridge.dispose(); });
      await tester.pump();
      unavailable = true;
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      muted = true;
      unavailable = false;
      await tester.pump(const Duration(seconds: 3));
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(room.session?.isHostMuted, isTrue);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await room.leaveRoom();
    });

    testWidgets('exhausted renewals release the old room and allow a muted same-channel retry', (tester) async {
      var attempts = 0;
      final env = await createJoinedController(
        platform: _MobileBridge('android'),
        onRenew: () async {
          attempts++;
          throw StateError('offline');
        },
      );
      final room = env.controller;
      addTearDown(() async {
        room.dispose();
        await env.bridge.dispose();
      });
      await room.leaveRoom();
      await room.enterSpaceVoice(() async => nextRoom());
      await room.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await tester.pump();
      for (final delay in [1, 3, 6]) {
        await tester.pump(Duration(seconds: delay));
      }
      expect(attempts, 3);
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      await tester.pump(const Duration(minutes: 5));
      expect(room.isInRoom, isFalse);
      expect(room.isBusy, isFalse);
      expect(room.statusMessage, contains('重新加入'));
      await room.enterSpaceVoice(() async => nextRoom());
      expect(room.isSpaceCall, isTrue);
      expect(room.connectionPhase, RoomConnectionPhase.connected);
      expect(room.isManualMuted, isTrue);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await room.leaveRoom();
      await tester.pump();
    });

    test('quick rejoin waits for the previous HTTP leave to finish', () async {
      final pending = Completer<void>();
      final release = Completer<void>();
      final order = <String>[];
      final env = await createJoinedController(onLeave: () async {
        order.add('leaving');
        if (!pending.isCompleted) pending.complete();
        await release.future;
        order.add('left');
      });
      final room = env.controller;
      addTearDown(() async {
        room.dispose();
        await env.bridge.dispose();
      });
      final leaving = room.leaveRoom();
      await pending.future.timeout(const Duration(seconds: 3));
      final rejoining = room.enterSpaceVoice(() async {
        order.add('admitted');
        return nextRoom();
      });
      await Future<void>.delayed(Duration.zero);
      expect(order, ['leaving']);
      release.complete();
      await Future.wait([leaving, rejoining]);
      expect(order, ['leaving', 'left', 'admitted']);
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_next']);
      expect(room.session?.roomId, 'rm_next');
    });

    test('switching during disconnect backoff cancels the old renewal before it starts', () async {
      var renewals = 0;
      final env = await createJoinedController(onRenew: () async {
        renewals++;
      });
      final room = env.controller;
      addTearDown(() async {
        room.dispose();
        await env.bridge.dispose();
      });
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await Future<void>.delayed(Duration.zero);
      expect(room.connectionPhase, RoomConnectionPhase.reconnecting);
      await room.leaveRoom();
      await room.enterSpaceVoice(() async => nextRoom(), startMuted: true);
      await Future<void>.delayed(const Duration(milliseconds: 1150));
      expect(renewals, 0);
      expect(room.session?.sessionToken, 'tok_next');
      expect(env.liveKit.connectedTokens, ['lk_1', 'lk_next']);
      expect(room.isManualMuted, isTrue);
    });

    for (final switchRooms in [false, true]) {
      test('late reconnect renewal cannot revive a call after ${switchRooms ? "switching rooms" : "leaving"}', () async {
        final renewing = Completer<void>();
        final release = Completer<void>();
        final env = await createJoinedController(onRenew: () {
          if (!renewing.isCompleted) renewing.complete();
          return release.future;
        });
        final room = env.controller;
        addTearDown(() async {
          room.dispose();
          await env.bridge.dispose();
        });
        env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
        await renewing.future.timeout(const Duration(seconds: 4));
        await room.leaveRoom();
        if (switchRooms) {
          await room.enterSpaceVoice(() async => nextRoom(), startMuted: true);
          expect(room.session?.roomId, 'rm_next');
        }
        env.liveKit.micEnabledHistory.clear();
        release.complete();
        await Future<void>.delayed(Duration.zero);
        expect(room.session?.roomId, switchRooms ? 'rm_next' : null);
        expect(room.session?.sessionToken, switchRooms ? 'tok_next' : null);
        expect(env.liveKit.connectedTokens, ['lk_1', if (switchRooms) 'lk_next']);
        expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
        if (switchRooms) expect(room.isManualMuted, isTrue);
      });
    }

    test('Windows follows changed defaults without reopening other devices', () async {
      final env = await joinWindows();
      final bridge = env.bridge;
      expect(bridge.watching, isTrue);
      expect(bridge.inputSelections, ['mic-b']);
      expect(bridge.outputSelections, ['out-b']);
      expect(env.liveKit.connectedInput, 'mic-b');
      expect(env.liveKit.connectedOutput, 'out-b');
      expect(env.controller.settings.selectedInputDeviceId, isNull);
      expect(env.controller.settings.selectedOutputDeviceId, isNull);

      // 只改系统默认项，不新增、移除任何设备。
      bridge.defaultOutput = 'out-c';
      await bridge.notifyDevices();
      expect(bridge.inputSelections, ['mic-b']);
      expect(bridge.outputSelections, ['out-b', 'out-c']);
      await env.controller.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      bridge.defaultInput = 'mic-c';
      await bridge.notifyDevices();
      await bridge.notifyDevices();
      expect(bridge.inputSelections, ['mic-b', 'mic-c']);
      expect(bridge.outputSelections, ['out-b', 'out-c']);
      expect(env.controller.isManualMuted, isTrue);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
      await env.controller.leaveRoom();
      expect(bridge.watching, isFalse);
    });

    test('Windows restores pinned devices and persists returning to automatic', () async {
      final env = await joinWindows(fixedInput: 'mic-a', fixedOutput: 'out-a');
      final bridge = env.bridge;
      expect(env.liveKit.connectedInput, 'mic-a');
      expect(env.liveKit.connectedOutput, 'out-a');
      bridge.defaultInput = 'mic-c';
      bridge.defaultOutput = 'out-c';
      await bridge.notifyDevices();
      expect(bridge.inputSelections, ['mic-a']);
      expect(bridge.outputSelections, ['out-a']);

      await env.controller.selectInputDevice('');
      expect(bridge.inputSelections, ['mic-a', 'mic-c']);
      expect(bridge.outputSelections, ['out-a']);
      expect((await env.profile.load()).selectedInputDeviceId, isNull);
      expect((await env.profile.load()).selectedOutputDeviceId, 'out-a');
      await env.controller.selectOutputDevice('');
      expect(bridge.outputSelections, ['out-a', 'out-c']);
      expect((await env.profile.load()).selectedOutputDeviceId, isNull);
    });

    test('Windows microphone removal stays safely muted across fallback', () async {
      final env = await joinWindows();
      expect(env.controller.isMicActivelyPublishing, isTrue);
      env.liveKit.micEnabledHistory.clear();
      env.bridge.inputs.remove('mic-b');
      env.bridge.defaultInput = 'mic-c';
      await env.bridge.notifyDevices(type: CallLifecycleEventType.audioDeviceLost);
      await env.bridge.notifyDevices();
      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
      expect(env.liveKit.micEnabledHistory, contains(false));
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
    });

    test('Windows gain is deferred until joining, clamped and mute-safe', () async {
      final env = await joinWindows(gainBeforeJoin: 130);
      final controller = env.controller;
      expect(env.bridge.gains.last, 130);
      await controller.setMicrophoneGainPercent(155);
      expect(env.bridge.gains.last, 155);
      // Dragging a slider writes only the final value after a short pause.
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect((await env.profile.load()).microphoneGainPercent, 155);
      await controller.setManualMuted(true);
      env.liveKit.micEnabledHistory.clear();
      await controller.setMicrophoneGainPercent(250);
      expect(controller.settings.microphoneGainPercent, 200);
      expect(env.bridge.gains.last, 200);
      await controller.setMicrophoneGainPercent(-10);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect((await env.profile.load()).microphoneGainPercent, 0);
      expect(env.bridge.gains.last, 0);
      expect(controller.isManualMuted, isTrue);
      expect(env.liveKit.micEnabledHistory, isNot(contains(true)));
    });

    test('audio settings apply now or on next unmute; a failed switch can retry', () async {
      final env = await createJoinedController();
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });
      final controller = env.controller;
      final mic = env.liveKit;
      final next = controller.settings.audioProcessing.copyWith(echoCancellation: false);
      mic.micEnabledHistory.clear();
      await controller.updateAudioProcessing(next);
      expect(mic.appliedAudio, same(next));
      expect(mic.micEnabledHistory, [true]);
      await controller.setManualMuted(true);
      mic.micEnabledHistory.clear();
      final muted = next.copyWith(echoCancellation: true, noiseSuppression: false);
      await controller.updateAudioProcessing(muted);
      await controller.retryMicrophoneSettings();
      expect(mic.micEnabledHistory, isEmpty);
      await controller.setManualMuted(false);
      expect(mic.appliedAudio, same(muted));
      mic.failMicrophone = true;
      final latest = muted.copyWith(autoGainControl: false);
      await controller.updateAudioProcessing(latest);
      expect(controller.microphoneError, contains('重试'));
      expect(mic.appliedAudio, same(muted));
      mic.failMicrophone = false;
      await controller.retryMicrophoneSettings();
      expect(controller.microphoneError, isNull);
      expect(mic.appliedAudio, same(latest));
    });

    test('manual mute stays muted across LiveKit reconnect, phone call, route switch and device switch', () async {
      final env = await createJoinedController();
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });

      // 手动静音
      await env.controller.toggleMute();
      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
      env.liveKit.micEnabledHistory.clear();

      // 模拟 LiveKit 断线重连
      env.liveKit.phase.add(RoomConnectionPhase.reconnecting);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      env.liveKit.phase.add(RoomConnectionPhase.connected);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
      expect(env.liveKit.micEnabledHistory.contains(true), isFalse);

      // 模拟来电中断与挂断恢复
      env.bridge.lifecycleCtrl.add(
        CallLifecycleEvent(
          type: CallLifecycleEventType.phoneCallStarted,
          timestamp: DateTime.now(),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      env.bridge.lifecycleCtrl.add(
        CallLifecycleEvent(
          type: CallLifecycleEventType.phoneCallEnded,
          timestamp: DateTime.now(),
          shouldResumeAudio: true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(env.controller.isManualMuted, isTrue);
      expect(env.liveKit.micEnabledHistory.contains(true), isFalse);

      // 模拟切换耳机路由与输入设备
      env.bridge.lifecycleCtrl.add(
        CallLifecycleEvent(
          type: CallLifecycleEventType.audioRouteChanged,
          timestamp: DateTime.now(),
          activeRoute: AudioOutputRoute.bluetooth,
        ),
      );
      await env.controller.selectAudioOutputRoute(AudioOutputRoute.speaker);
      await env.controller.selectInputDevice('mic-usb-2');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
      expect(env.liveKit.micEnabledHistory.contains(true), isFalse);

      // 模拟意外断开并触发 /api/v1/sessions/renew 自动重连
      env.liveKit.disconnected.add(const LiveKitDisconnectInfo(reasonName: 'signal'));
      await Future<void>.delayed(const Duration(milliseconds: 1150));

      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
      expect(env.liveKit.micEnabledHistory.contains(true), isFalse);
    });

    test('PTT holds for 180ms release tail and safe-mutes on error or audio device loss', () async {
      final env = await createJoinedController(pttDelayMs: 60);
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });

      await env.controller.setInputMode(VoiceInputMode.ptt);
      expect(env.controller.isMicActivelyPublishing, isFalse);

      // 按下鼠标侧键 1 (VK_XBUTTON1 = 0x05)
      env.bridge.pttCtrl.add(
        PttKeyEvent(
          pressed: true,
          virtualKeyCode: 0x05,
          timestamp: DateTime.now(),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(env.controller.isPttTransmitting, isTrue);
      expect(env.controller.isMicActivelyPublishing, isTrue);

      // 松手：延尾期间仍然保持发送
      env.bridge.pttCtrl.add(
        PttKeyEvent(
          pressed: false,
          virtualKeyCode: 0x05,
          timestamp: DateTime.now(),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(env.controller.isPttTransmitting, isTrue);

      // 超过延尾时间后自动闭麦
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(env.controller.isPttTransmitting, isFalse);
      expect(env.controller.isMicActivelyPublishing, isFalse);

      // PTT 异常触发安全静音
      env.bridge.pttCtrl.add(
        PttKeyEvent(
          pressed: false,
          virtualKeyCode: 0x05,
          timestamp: DateTime.now(),
          isErrorSafeMute: true,
          errorMessage: '读取失败',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(env.controller.isManualMuted, isTrue);
      expect(env.controller.isMicActivelyPublishing, isFalse);
    });

    test('temporary chat retains at most 100 messages in memory', () async {
      final env = await createJoinedController();
      addTearDown(() async {
        env.controller.dispose();
        await env.bridge.dispose();
      });

      for (var i = 0; i < 115; i++) {
        await env.controller.sendChatMessage('报点消息 #$i');
      }
      expect(env.controller.chatMessages.length, 100);
      expect(env.controller.chatMessages.first.text, '报点消息 #15');
      expect(env.controller.chatMessages.last.text, '报点消息 #114');
    });
  });

  group('WindowsPlatformBridge global PTT polling', () {
    test('detects VK_XBUTTON1 press/release and triggers safe-mute on polling error', () async {
      var simulatedKeyState = 0;
      var shouldThrow = false;
      final bridge = WindowsPlatformBridge(
        profileId: 'win-test',
        enableNativeDesktopChrome: false,
        pttPollInterval: const Duration(hours: 1),
        keyStateReader: (vk) {
          if (shouldThrow) {
            throw StateError('win32 read error');
          }
          expect(vk, 0x05);
          return simulatedKeyState;
        },
      );
      addTearDown(() async => bridge.dispose());

      final events = <PttKeyEvent>[];
      final sub = bridge.pttEvents.listen(events.add);
      addTearDown(sub.cancel);

      await bridge.configureGlobalPtt(
        enabled: true,
        binding: const PttKeyBinding(
          virtualKeyCode: 0x05,
          displayName: '鼠标侧键 1 (XButton1)',
        ),
      );

      simulatedKeyState = 0x8000;
      bridge.pollPttKeyStateOnce();
      simulatedKeyState = 0x0000;
      bridge.pollPttKeyStateOnce();
      shouldThrow = true;
      bridge.pollPttKeyStateOnce();

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(events.length, 3);
      expect(events[0].pressed, isTrue);
      expect(events[0].isErrorSafeMute, isFalse);
      expect(events[1].pressed, isFalse);
      expect(events[1].isErrorSafeMute, isFalse);
      expect(events[2].pressed, isFalse);
      expect(events[2].isErrorSafeMute, isTrue);
    });
  });
}
