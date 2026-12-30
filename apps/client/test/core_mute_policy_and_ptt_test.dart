import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/mic_policy.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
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

class _FakeLiveKitAdapter implements LiveKitAdapter {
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
    micEnabledHistory.add(initialMicEnabled);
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
    })> createJoinedController({int pttDelayMs = 180}) async {
      final bridge = _ControllableBridge();
      final liveKit = _FakeLiveKitAdapter();
      final store = InMemoryProfileStore(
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
              'sessionExpiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_1',
            },
            201,
          );
        }
        if (request.url.path == '/api/v1/sessions/renew') {
          return jsonResp(
            <String, Object?>{
              'roomId': 'rm_test',
              'roomName': '开黑测试房',
              'participantId': 'p_self',
              'role': 'host',
              'isLocked': false,
              'isHostMuted': false,
              'sessionToken': 'tok_2',
              'sessionExpiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_2',
            },
            200,
          );
        }
        if (request.url.path.endsWith('/state')) {
          return jsonResp(
            <String, Object?>{
              'roomId': 'rm_test',
              'roomName': '开黑测试房',
              'isLocked': false,
              'inviteActive': true,
              'inviteCode': 'TM-TEST-0001',
              'members': <Map<String, Object?>>[
                <String, Object?>{
                  'participantId': 'p_self',
                  'nickname': '张三',
                  'role': 'host',
                  'isHostMuted': false,
                },
              ],
            },
            200,
          );
        }
        return jsonResp(const <String, Object?>{'ok': true}, 200);
      });

      final controller = VoiceRoomController(
        platformBridge: bridge,
        profileStore: store,
        apiClient: TuoMengApiClient(httpClient: mockHttp),
        liveKitAdapter: liveKit,
      );
      await controller.initialize();
      final ok = await controller.createRoom(
        serverUrl: 'http://127.0.0.1:8780',
        nickname: '张三',
        roomName: '开黑测试房',
      );
      expect(ok, isTrue);
      return (controller: controller, bridge: bridge, liveKit: liveKit);
    }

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
