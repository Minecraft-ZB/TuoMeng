import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/channel_sounds.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Media extends RealLiveKitAdapter {
  bool fail = false;
  final phases = StreamController<RoomConnectionPhase>.broadcast();
  final peers = StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();

  @override
  Stream<RoomConnectionPhase> get connectionPhaseStream => phases.stream;

  @override
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream =>
      peers.stream;

  void roster(List<String> ids) {
    peers.add([
      for (final id in ids)
        LiveKitRemoteParticipantSnapshot(
          identity: id,
          name: id,
          isMuted: false,
          isSpeaking: false,
        ),
    ]);
  }

  @override
  Future<void> connect({
    required String url,
    required String token,
    required AudioProcessingSettings audioProcessing,
    required bool initialMicEnabled,
    String? inputDeviceId,
    String? outputDeviceId,
  }) async {
    if (fail) throw StateError('media unavailable');
    phases.add(RoomConnectionPhase.connected);
    roster(['a']);
  }

  @override
  Future<void> dispose() async {
    await phases.close();
    await peers.close();
    await super.dispose();
  }
}

Future<RoomSessionData> _admit() async => RoomSessionData(
      roomId: 'room',
      roomName: 'voice',
      participantId: 'self',
      nickname: '小队员',
      role: 'member',
      isLocked: false,
      isHostMuted: false,
      sessionToken: 'mock',
      sessionExpiresAt: DateTime.now().add(const Duration(minutes: 10)),
      livekitUrl: 'wss://voice.example.com',
      livekitToken: 'mock',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cues = <ChannelCue>[];
  late VoiceRoomController controller;
  late _Media media;
  late InMemoryProfileStore store;

  setUp(() {
    cues.clear();
    media = _Media();
    store = InMemoryProfileStore();
    controller = VoiceRoomController(
      platformBridge: FallbackPlatformBridge(),
      profileStore: store,
      apiClient: TuoMengApiClient(),
      liveKitAdapter: media,
      channelSounds: ChannelSounds(play: (cue) async => cues.add(cue)),
    );
  });

  tearDown(() async {
    controller.dispose();
    await controller.bridge.dispose();
  });

  test('both packaged channel cues contain different PCM audio', () async {
    final samples = <Uint8List>[];
    for (final cue in ChannelCue.values) {
      final wave = await rootBundle.load('assets/sounds/${cue.name}.wav');
      final bytes = Uint8List.sublistView(wave);
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(bytes.sublist(8, 12)), 'WAVE');
      expect(wave.getUint16(20, Endian.little), 1);
      expect(bytes.skip(44).any((value) => value != 0), isTrue);
      samples.add(bytes);
    }
    expect(samples.first, isNot(orderedEquals(samples.last)));
  });

  testWidgets('only an established call plays local entry and exit once', (tester) async {
    await controller.initialize();
    expect(cues, isEmpty);
    media.fail = true;
    await expectLater(controller.enterSpaceVoice(_admit), throwsStateError);
    expect(cues, isEmpty);
    media.fail = false;
    await controller.enterSpaceVoice(_admit);
    await tester.pump(const Duration(seconds: 1));
    expect(cues, [ChannelCue.join]);
    await controller.leaveRoom();
    await controller.leaveRoom();
    expect(cues, [ChannelCue.join, ChannelCue.leave]);
  });

  testWidgets('group changes coalesce, brief reconnects and repeated rosters stay silent', (tester) async {
    await controller.initialize();
    await controller.enterSpaceVoice(_admit);
    await tester.pump(const Duration(seconds: 1));
    media.roster(['a', 'b']);
    media.roster(['a', 'b', 'c']);
    media.roster(['c', 'b', 'a']);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(cues, [ChannelCue.join, ChannelCue.join]);
    media.roster(['a', 'b']);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    media.roster(['a', 'b', 'c']);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(cues.length, 2);
    media.phases.add(RoomConnectionPhase.reconnecting);
    await tester.pump();
    media.roster([]);
    await tester.pump();
    media.phases.add(RoomConnectionPhase.connected);
    await tester.pump();
    media.roster(['a', 'b']);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(cues.length, 2);
    media.roster(['a']);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(cues.last, ChannelCue.leave);
    expect(cues.length, 3);
    await controller.toggleDeafen();
    media.roster(['a', 'c']);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await controller.leaveRoom();
    expect(cues.length, 3);
  });

  testWidgets('old profiles default on; switching off is durable and cancels pending cues', (tester) async {
    expect(UserProfileSettings.fromJson({}, fallbackClientId: 'old').channelSoundsEnabled, isTrue);
    await controller.initialize();
    await controller.enterSpaceVoice(_admit);
    await tester.pump(const Duration(seconds: 1));
    media.roster(['a', 'b']);
    await tester.pump();
    await controller.setChannelSoundsEnabled(false);
    await tester.pump(const Duration(seconds: 1));
    await controller.leaveRoom();
    await controller.enterSpaceVoice(_admit);
    await controller.leaveRoom();
    expect(cues, [ChannelCue.join]);
    final saved = (await store.load()).copyWith(nickname: 'new').toJson();
    expect(UserProfileSettings.fromJson(saved, fallbackClientId: 'old').channelSoundsEnabled, isFalse);
  });

  test('cue failures do not escape into the call lifecycle', () async {
    final sounds = ChannelSounds(play: (_) async => throw StateError('output missing'));
    sounds.entered([], audible: true);
    sounds.left(audible: true);
    await Future<void>.delayed(Duration.zero);
  });
}
