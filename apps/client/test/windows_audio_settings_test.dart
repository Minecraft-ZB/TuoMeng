import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/room/room_page.dart';
import 'package:tuomeng/features/settings/settings_page.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
import 'package:tuomeng/platform/playback_suppression.dart';
import 'package:tuomeng/platform/windows_audio.dart';

class _Bridge extends FallbackPlatformBridge {
  _Bridge(this.platformName);

  @override
  final String platformName;

  @override
  bool get supportsExplicitAudioDeviceSelection => platformName == 'windows';
}

// Exercise the UI against controlled device changes. No platform devices are
// opened and the server and microphone are never contacted.
class _Room extends VoiceRoomController {
  _Room(PlatformBridge bridge)
    : super(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(),
        liveKitAdapter: RealLiveKitAdapter(),
      );

  @override
  UserProfileSettings settings = const UserProfileSettings(clientId: 'test');
  @override
  final ValueNotifier<PlaybackReport> playbackReport = ValueNotifier<PlaybackReport>(
    (state: PlaybackState.off, mode: null, delayMs: null, reductionDb: null),
  );
  @override
  Future<void> setPlaybackSuppression(bool enabled, {PlaybackMode? mode}) async {
    settings = settings.copyWith(
      playbackSuppressionEnabled: enabled,
      playbackMode: mode,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    playbackReport.dispose();
    super.dispose();
  }

  @override
  String? microphoneGainError;
  @override
  String? audioDeviceWarning;
  @override
  String? voiceQualityError;
  @override
  RoomSessionData? session;
  @override
  bool get isInRoom => session != null;
  @override
  bool get isSpaceCall => isInRoom;
  double peerVolume = 1;
  @override
  List<RoomMemberView> get members => [
    for (final local in [true, false])
      RoomMemberView(
        participantId: local ? 'player' : 'peer',
        nickname: local ? '自己' : '队友',
        role: 'member',
        isLocal: local,
        isSpeaking: false,
        isMuted: false,
        isHostMuted: false,
        isDeafened: false,
        inputMode: local ? VoiceInputMode.vad : VoiceInputMode.ptt,
        volume: local ? 1 : peerVolume,
      ),
  ];
  @override
  Future<void> setMemberVolume(String participantId, double volume) async {
    expect(participantId, 'peer');
    peerVolume = volume;
    notifyListeners();
  }

  @override
  RoomConnectionPhase connectionPhase = RoomConnectionPhase.connected;
  @override
  bool isMicActivelyPublishing = true;
  @override
  NetworkMetricsSnapshot networkMetrics = const NetworkMetricsSnapshot();
  void sample(NetworkMetricsSnapshot next) {
    networkMetrics = next;
    notifyListeners();
  }

  @override
  Future<void> setVoiceQuality(VoiceQuality quality) async {
    if (voiceQualityError == null) {
      settings = settings.copyWith(voiceQuality: quality);
    }
    notifyListeners();
  }

  @override
  List<PlatformAudioDevice> audioDevices = [];
  @override
  Future<void> refreshAudioDevices() async {}
  @override
  List<PlatformAudioDevice> get inputDevices =>
      audioDevices.where((d) => d.kind == AudioDeviceKind.input).toList();
  @override
  List<PlatformAudioDevice> get outputDevices =>
      audioDevices.where((d) => d.kind == AudioDeviceKind.output).toList();

  String? lastMic;
  String? lastOutput;
  @override
  Future<void> setMicrophoneGainPercent(int gain) async {
    settings = settings.copyWith(microphoneGainPercent: gain);
    notifyListeners();
  }

  @override
  Future<void> selectInputDevice(String id) async {
    lastMic = id;
    settings = settings.copyWith(
      selectedInputDeviceId: id,
      clearSelectedInputDevice: id.isEmpty,
    );
    notifyListeners();
  }

  @override
  Future<void> selectOutputDevice(String id) async {
    lastOutput = id;
    settings = settings.copyWith(
      selectedOutputDeviceId: id,
      clearSelectedOutputDevice: id.isEmpty,
    );
    notifyListeners();
  }

  void devices(List<PlatformAudioDevice> next) {
    audioDevices = next;
    notifyListeners();
  }
}

const _usb = PlatformAudioDevice(
  id: 'usb',
  label: '桌面麦克风',
  kind: AudioDeviceKind.input,
);
const _builtIn = PlatformAudioDevice(
  id: 'internal',
  label: '内置麦克风',
  kind: AudioDeviceKind.input,
  isDefault: true,
);
const _speaker = PlatformAudioDevice(
  id: 'bt',
  label: '蓝牙音箱',
  kind: AudioDeviceKind.output,
  isDefault: true,
);

Future<_Room> _open(
  WidgetTester tester, {
  String platform = 'windows',
  bool inVoice = false,
}) async {
  final bridge = _Bridge(platform);
  final room = _Room(bridge);
  if (inVoice) {
    room.session = RoomSessionData(
      roomId: 's1',
      roomName: '测试小队',
      participantId: 'player',
      nickname: '用户',
      role: 'member',
      isLocked: false,
      isHostMuted: false,
      sessionToken: '',
      sessionExpiresAt: DateTime.utc(2050),
      livekitUrl: '',
      livekitToken: '',
    );
  }
  final updates = TuoMengUpdateService(
    bridge: bridge,
    isInActiveCall: () => false,
  );
  addTearDown(() async {
    room.dispose();
    updates.dispose();
    await bridge.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      home: inVoice
          ? RoomPage(controller: room, updateService: updates)
          : SettingsPage(controller: room, updateService: updates),
    ),
  );
  await tester.pumpAndSettle();
  return room;
}

void main() {
  testWidgets('enhanced noise is opt-in, persistent, and needs native acknowledgement',
      (tester) async {
    final initial = UserProfileSettings.fromJson({}, fallbackClientId: 'local');
    expect(initial.enhancedNoiseSuppression, isFalse);
    expect(initial.legacyEcho, isFalse);
    final legacy = initial.copyWith(legacyEcho: true, manualMuted: true);
    final stored = UserProfileSettings.fromJson(
      legacy.toJson(),
      fallbackClientId: 'local',
    );
    expect(stored.legacyEcho, isTrue);
    expect(stored.manualMuted, isTrue);
    final selected = initial.copyWith(enhancedNoiseSuppression: true);
    expect(
      UserProfileSettings.fromJson(selected.toJson(), fallbackClientId: 'local')
          .enhancedNoiseSuppression,
      isTrue,
    );
    const channel = MethodChannel('tuomeng/windows_audio');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw MissingPluginException();
    });
    expect(await requestEnhancedNoiseSuppression(true), isFalse);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setEnhancedNoiseSuppression');
      expect(call.arguments, true);
      return true;
    });
    expect(await requestEnhancedNoiseSuppression(true), isTrue);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setLegacyEcho');
      expect(call.arguments, false);
      return true;
    });
    expect(await requestLegacyEcho(false), isTrue);
  });

  testWidgets('local echo test requires consent, replays both versions and clears on close', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final calls = <MethodCall>[];
    const channel = MethodChannel('tuomeng/windows_audio');
    final messenger = tester.binding.defaultBinaryMessenger;
    var stage = 'recording';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'echoTestInfo') {
        return {'state': stage, 'elapsed': 5500, 'reduction': 10, 'bluetooth': true,
          'matchedMs': 1520, 'delayMs': 295};
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final room = await _open(tester);
    room.devices([_builtIn, _speaker, _usb]);
    await room.selectInputDevice('usb');
    await tester.pumpAndSettle();
    final item = find.byKey(const Key('local_echo_test'));
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(find.textContaining('桌面麦克风  →  蓝牙音箱'), findsOneWidget);
    expect(room.isBusy, isTrue);
    expect(calls.where((c) => c.method == 'startEchoTest'), isEmpty);
    await tester.tap(find.text('开始测试'));
    await tester.pump();
    expect(calls.firstWhere((c) => c.method == 'startEchoTest').arguments,
        {'input':'usb', 'output':'bt', 'mode':'auto', 'flags':7, 'gain':100});
    expect(find.textContaining('现在跟着说'), findsOneWidget);
    stage = 'ready';
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.textContaining('降低约 10 dB'), findsOneWidget);
    expect(find.textContaining('匹配到 1.52 秒回声，延迟约 295 毫秒'), findsOneWidget);
    for (final which in ['听处理前', '听处理后']) {
      await tester.tap(find.text(which));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
    }
    expect(calls.where((c) => c.method == 'playEchoTest').map((c) => c.arguments), [false,true]);
    await tester.tap(find.text('关闭并清空'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'stopEchoTest');
    expect(room.isBusy, isFalse);
    expect(room.isInRoom, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile settings do not offer the Windows recorder', (tester) async {
    await _open(tester, platform: 'android');
    expect(find.byKey(const Key('local_echo_test')), findsNothing);
  });

  testWidgets(
    'room sliders directly adjust mic and individual listening volume',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1120, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final room = await _open(tester, inVoice: true);
      final mic = find.byKey(const Key('room_volume_player'));
      final peer = find.byKey(const Key('room_volume_peer'));
      expect(mic.hitTestable(), findsOneWidget);
      expect(peer.hitTestable(), findsOneWidget);
      await tester.drag(mic, const Offset(800, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 200);
      expect(room.peerVolume, 1);
      await tester.drag(peer, const Offset(800, 0));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 2);
      expect(find.text('按键说话'), findsOneWidget);
      await tester.drag(peer, const Offset(-800, 0));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 0);
      expect(room.settings.microphoneGainPercent, 200);
      await tester.tap(find.byKey(const Key('volume_reset_peer')));
      await tester.tap(find.byKey(const Key('volume_reset_player')));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 1);
      expect(room.settings.microphoneGainPercent, 100);
      await tester.binding.setSurfaceSize(const Size(320, 568));
      await tester.pumpAndSettle();
      expect(mic.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final platform in ['android', 'ios']) {
    testWidgets('$platform supports 200% listening and no PTT in either layout', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1120, 730));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final room = await _open(tester, inVoice: true, platform: platform);
      expect(find.byKey(const Key('room_volume_player')), findsNothing);
      final peer = find.byKey(const Key('room_volume_peer'));
      expect(peer,findsNothing);
      expect(room.peerVolume, 1);
      await tester.tap(find.byKey(const Key('open_volume_peer')));
      await tester.pumpAndSettle();
      final edge=tester.getTopRight(peer)+const Offset(-24,24);
      await tester.tapAt(edge);
      await tester.dragFrom(edge,const Offset(-120,0));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 1,reason:'a tap or swipe away from the slider thumb cannot change audio');
      await tester.tap(find.byTooltip('增大 5%'));
      await tester.pumpAndSettle();
      expect(room.peerVolume,1.05);
      await tester.tap(find.byTooltip('减小 5%'));
      await tester.pumpAndSettle();
      await tester.drag(peer, const Offset(800, 0));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 2);
      await tester.tap(find.byKey(const Key('volume_reset_peer')));
      await tester.pumpAndSettle();
      expect(room.peerVolume, 1);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(peer,findsNothing);
      for (final size in [const Size(1120, 730), const Size(320, 568)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpAndSettle();
        expect(find.textContaining('按键说话'), findsNothing);
        expect(find.byTooltip('切换说话模式'), findsNothing);
        expect(find.byKey(const Key('ptt_hold_button')), findsNothing);
        expect(find.byKey(const Key('mute_toggle_button')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('$platform voice settings keep quality without push-to-talk', (tester) async {
      await _open(tester, platform: platform);
      expect(find.byKey(const Key('playback_suppression')), findsNothing);
      expect(find.byKey(const Key('windows_enhanced_noise')), findsNothing);
      expect(find.byKey(const Key('windows_legacy_echo')), findsNothing);
      expect(find.byKey(const Key('playback_mode')), findsNothing);
      expect(find.text('语音音质'), findsOneWidget);
      expect(find.textContaining('按键说话'), findsNothing);
      expect(find.textContaining('按住说话'), findsNothing);
      expect(find.byType(SegmentedButton<VoiceInputMode>), findsNothing);
    });
  }

  testWidgets(
    'Windows shows live echo and double talk reports without promising elimination',
    (tester) async {
      final room = await _open(tester);
      final mode = find.byKey(const Key('playback_mode'));
      await tester.ensureVisible(mode);
      await tester.pumpAndSettle();
      expect(find.text('自动识别'), findsOneWidget);
      expect(find.text('开麦后检测'), findsOneWidget);
      expect(find.textContaining(' dB'), findsNothing);
      room.playbackReport.value = (
        state: PlaybackState.matched,
        mode: PlaybackMode.bluetooth,
        delayMs: 265,
        reductionDb: 8,
      );
      await tester.pump();
      expect(find.text('蓝牙音箱 · 已识别回声'), findsOneWidget);
      expect(find.textContaining('回声延迟约 265 ms'), findsNothing);
      final details = find.byKey(const Key('playback_details'));
      await tester.ensureVisible(details);
      await tester.pumpAndSettle();
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.textContaining('回声延迟约 265 ms'), findsOneWidget);
      expect(find.textContaining('整体压低 8 dB'), findsOneWidget);
      expect(find.textContaining('仅统计匹配时段的整体压低量'), findsOneWidget);
      expect(find.textContaining('蓝牙耳机请手选「耳机」'), findsOneWidget);
      expect(room.settings.playbackMode, PlaybackMode.auto);
      expect(room.settings.audioProcessing.autoGainControl, isTrue);
      await tester.binding.setSurfaceSize(const Size(320, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      room.playbackReport.value = (
        state: PlaybackState.doubleTalk,
        mode: PlaybackMode.bluetooth,
        delayMs: 291,
        reductionDb: null,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('双方同时说话'), findsOneWidget);
      expect(find.textContaining(' dB'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(mode);
      await tester.pumpAndSettle();
      await tester.tap(mode);
      await tester.pumpAndSettle();
      expect(find.text('普通音箱').last, findsOneWidget);
      expect(find.text('蓝牙音箱').last, findsOneWidget);
      await tester.tap(find.text('耳机').last);
      await tester.pumpAndSettle();
      expect(room.settings.playbackMode, PlaybackMode.headphones);
      room.playbackReport.value = (
        state: PlaybackState.headphones,
        mode: PlaybackMode.headphones,
        delayMs: null,
        reductionDb: null,
      );
      await tester.pump();
      expect(find.textContaining('跳过外放处理'), findsOneWidget);
      expect(find.textContaining('蓝牙耳机请手选「耳机」'), findsNothing);
      expect(find.textContaining('291 ms'), findsNothing);
      expect(room.settings.audioProcessing.echoCancellation, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'gain can reach 0 and 200 before loading devices and resets to 100',
    (tester) async {
      final room = await _open(tester);
      final slider = find.byKey(const Key('microphone_gain'));
      expect(find.byKey(const Key('playback_suppression')), findsOneWidget);
      expect(find.byKey(const Key('windows_enhanced_noise')), findsOneWidget);
      expect(find.byKey(const Key('windows_legacy_echo')), findsOneWidget);
      expect(find.textContaining('参考声音不会保存或上传'), findsOneWidget);
      await tester.ensureVisible(slider);
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(slider).value, 100);
      await tester.drag(slider, const Offset(800, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 200);
      expect(find.text('200%'), findsOneWidget);
      await tester.drag(slider, const Offset(-800, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 0);
      expect(find.textContaining('队友听不到'), findsOneWidget);
      room.microphoneGainError = '发送音量修改失败';
      await tester.ensureVisible(find.text('还原 100%'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('还原 100%'));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 100);
      expect(find.text('发送音量修改失败'), findsOneWidget);
      expect(room.audioDevices, isEmpty);
    },
  );

  testWidgets(
    'follow the actual default, pin each device, report loss and follow again',
    (tester) async {
      final room = await _open(tester);
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();
      final mic = find.byKey(const Key('windows_input'));
      final out = find.byKey(const Key('windows_output'));
      String? selected(Finder field) =>
          tester.widget<DropdownButton<String>>(field).value;
      expect(selected(mic), '');
      expect(selected(out), '');
      room.devices([_usb, _builtIn, _speaker]);
      await tester.pumpAndSettle();
      expect(find.text('跟随系统 · 内置麦克风'), findsOneWidget);
      expect(find.text('跟随系统 · 蓝牙音箱'), findsOneWidget);
      Future<void> choose(Finder field, String label) async {
        await tester.tap(field);
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      await choose(mic, '桌面麦克风');
      await choose(out, '蓝牙音箱');
      expect(selected(mic), 'usb');
      expect(selected(out), 'bt');
      room.audioDeviceWarning = '设备切换未完成';
      room.devices([_builtIn]);
      await tester.pumpAndSettle();
      expect(selected(mic), 'usb');
      expect(selected(out), 'bt');
      expect(find.textContaining('已离线'), findsNWidgets(2));
      expect(find.text('设备切换未完成'), findsOneWidget);
      await choose(mic, '跟随系统 · 内置麦克风');
      await choose(out, '跟随系统');
      expect(room.lastMic, '');
      expect(room.lastOutput, '');
      room.devices([_usb.copyWith(isDefault: true), _speaker]);
      await tester.pumpAndSettle();
      expect(find.text('跟随系统 · 桌面麦克风'), findsOneWidget);
      expect(selected(mic), '');
      expect(selected(out), '');
    },
  );

  testWidgets('legacy aliases and duplicate devices yield one stable choice', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final room = await _open(tester);
    room.settings = room.settings.copyWith(
      selectedInputDeviceId: 'default',
      selectedOutputDeviceId: '',
    );
    room.devices([
      _builtIn.copyWith(id: 'default'),
      _usb,
      _usb,
      _speaker.copyWith(label: '蓝牙音箱（带有很长的描述和设备型号的音频设备）'),
    ]);
    await tester.tap(find.text('设备'));
    await tester.pumpAndSettle();
    final mic = tester.widget<DropdownButton<String>>(
      find.byKey(const Key('windows_input')),
    );
    expect(mic.value, '');
    expect(mic.items!.map((item) => item.value), ['', 'usb']);
    expect(find.text('跟随系统 · 内置麦克风'), findsOneWidget);
    expect(find.textContaining('跟随系统 · 蓝牙音箱'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('live send rate stays separate from the selected quality cap', (
    tester,
  ) async {
    final room = await _open(tester, inVoice: true);
    final bar = find.byKey(const Key('voice_network'));
    expect(find.textContaining('发送 采样中'), findsOneWidget);
    room.sample(
      const NetworkMetricsSnapshot(
        rttMs: 24,
        sendKbps: 18.25,
        packetLossPercent: 0.5,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('发送 18.3 kbps'), findsOneWidget);
    expect(find.textContaining('延迟 24 ms'), findsOneWidget);
    await tester.tap(bar);
    await tester.pumpAndSettle();
    expect(find.text('标准'), findsOneWidget);
    expect(find.text('48 kbps'), findsOneWidget);
    expect(find.text('0.5%'), findsOneWidget);
    room.sample(const NetworkMetricsSnapshot(rttMs: 39, sendKbps: 25.7));
    await tester.pumpAndSettle();
    expect(find.text('39 ms'), findsOneWidget);
    expect(find.text('25.7 kbps'), findsOneWidget);
    expect(find.textContaining('18.3 kbps'), findsNothing);
    await tester.tap(find.text('调整音质'));
    await tester.pumpAndSettle();
    final picker = find.byKey(const Key('voice_quality'));
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('高清 · 上限 96 kbps').last);
    await tester.pumpAndSettle();
    expect(room.settings.voiceQuality, VoiceQuality.high);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('最高 · 上限 320 kbps').last);
    await tester.pumpAndSettle();
    expect(room.settings.voiceQuality, VoiceQuality.maximum);
    expect(find.text('当前发送 · 25.7 kbps'), findsOneWidget);
    room.voiceQualityError = '本次音质切换未生效，请稍后重试。';
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('省流 · 上限 24 kbps').last);
    await tester.pumpAndSettle();
    expect(room.settings.voiceQuality, VoiceQuality.maximum);
    expect(find.text(room.voiceQualityError!), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('发送 25.7 kbps'), findsOneWidget);
    room.isMicActivelyPublishing = false;
    room.sample(const NetworkMetricsSnapshot(rttMs: 40, sendKbps: 25.7));
    await tester.pumpAndSettle();
    expect(find.textContaining('语音未发送'), findsOneWidget);
    expect(find.textContaining('25.7 kbps'), findsNothing);
  });

  testWidgets(
    'compact call has fresh metrics and hides old samples on reconnect',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final room = await _open(tester, inVoice: true, platform: 'android');
      room.sample(const NetworkMetricsSnapshot(rttMs: 120, sendKbps: 87.3));
      await tester.pumpAndSettle();
      expect(find.textContaining('发送 87.3 kbps').hitTestable(), findsOneWidget);
      room.connectionPhase = RoomConnectionPhase.reconnecting;
      room.sample(room.networkMetrics);
      await tester.pumpAndSettle();
      expect(find.textContaining('87.3 kbps'), findsNothing);
      expect(find.textContaining('120 ms'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mobile keeps its native audio settings', (tester) async {
    await _open(tester, platform: 'android');
    expect(find.byKey(const Key('microphone_gain')), findsNothing);
    await tester.tap(find.text('设备'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('windows_input')), findsNothing);
    expect(find.byKey(const Key('windows_output')), findsNothing);
  });
}
