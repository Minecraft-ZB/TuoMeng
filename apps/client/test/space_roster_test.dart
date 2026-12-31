import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/channel_sounds.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _RosterApi extends TuoMengApiClient {
  List<String> ids = ['old'];
  int requests = 0;
  Completer<void>? holdNext;

  @override
  Future<RoomServerSnapshot> getRoomState({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
    bool checkVoice = false,
  }) async {
    requests++;
    final held = holdNext;
    holdNext = null;
    final snapshot = RoomServerSnapshot(
      roomId: roomId,
      roomName: '大厅',
      isLocked: false,
      inviteActive: false,
      members: [
        for (final id in ids)
          ServerRoomMember(
            participantId: id,
            nickname: '小满',
            role: 'host',
            isHostMuted: true,
          ),
      ],
    );
    await held?.future;
    return snapshot;
  }

  @override
  Future<void> leaveRoom({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
  }) async {}
}

class _Media extends RealLiveKitAdapter {
  final rosters =
      StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();
  final speaking = StreamController<Set<String>>.broadcast();
  final hostMute = StreamController<bool>.broadcast();
  final phases = StreamController<RoomConnectionPhase>.broadcast();

  double? localLevel;
  int samples = 0;
  @override
  bool get isMicrophoneLive => localLevel != null;
  @override
  Future<double?> localMicrophoneLevel() async {
    samples++;
    return localLevel;
  }

  @override
  Stream<Set<String>> get activeSpeakersStream => speaking.stream;
  @override
  Stream<bool> get localHostMutedStream => hostMute.stream;
  @override
  Stream<RoomConnectionPhase> get connectionPhaseStream => phases.stream;

  @override
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream =>
      rosters.stream;

  void emit(List<String> ids) {
    rosters.add([
      for (final id in ids)
        LiveKitRemoteParticipantSnapshot(
          identity: id,
          name: '小满',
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
  }) async {}

  @override
  Future<void> dispose() async {
    await speaking.close();
    await hostMute.close();
    await phases.close();
    await rosters.close();
    await super.dispose();
  }
}

Future<RoomSessionData> _admit() async => RoomSessionData(
  roomId: 'room',
  roomName: '大厅',
  participantId: 'self',
  nickname: '小满',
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
  late _RosterApi api;
  late _Media media;
  late VoiceRoomController room;

  setUp(() {
    api = _RosterApi();
    media = _Media();
    room = VoiceRoomController(
      platformBridge: FallbackPlatformBridge(),
      apiClient: api,
      profileStore: InMemoryProfileStore(
        const UserProfileSettings(
          clientId: 'test',
          serverUrl: 'https://example.invalid',
        ),
      ),
      liveKitAdapter: media,
      channelSounds: ChannelSounds(play: (_) async {}),
    );
  });

  tearDown(() async {
    room.dispose();
    await room.bridge.dispose();
  });

  List<String> ids() => room.members.map((m) => m.participantId).toList();

  testWidgets(
    'local activity never waits for the server and cannot override mute or disconnect',
    (tester) async {
      await room.initialize();
      media.localLevel = .035;
      await room.enterSpaceVoice(_admit);
      await tester.pump(const Duration(milliseconds: 85));
      expect(room.members.first.isSpeaking, isTrue);
      media.speaking.add({'old'});
      await tester.pump();
      expect(room.members.first.isSpeaking, isTrue);
      expect(room.members.last.isSpeaking, isTrue);
      await room.setManualMuted(true);
      final mutedSamples = media.samples;
      media.speaking.add({'self'});
      await tester.pump(const Duration(milliseconds: 210));
      expect(room.members.first.isSpeaking, isFalse);
      expect(media.samples, mutedSamples);
      await room.setManualMuted(false);
      expect(room.members.first.isSpeaking, isFalse);
      await tester.pump(const Duration(milliseconds: 85));
      expect(room.members.first.isSpeaking, isTrue);
      media.hostMute.add(true);
      await tester.pump();
      expect(room.members.first.isSpeaking, isFalse);
      media.hostMute.add(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 85));
      expect(room.members.first.isSpeaking, isTrue);
      media.phases.add(RoomConnectionPhase.reconnecting);
      await tester.pump();
      expect(room.members.first.isSpeaking, isFalse);
      await room.leaveRoom();
      final endedSamples = media.samples;
      await tester.pump(const Duration(milliseconds: 350));
      expect(media.samples, endedSamples);
    },
  );

  testWidgets(
    'rapid rejoin replaces the old ID even before the next HTTP poll',
    (tester) async {
      await room.initialize();
      await room.enterSpaceVoice(_admit);
      await tester.pump();
      media.emit(['old']);
      await tester.pump();
      expect(ids(), ['self', 'old']);
      expect(room.members.last.isHostMuted, isTrue);

      media.emit([]);
      media.emit(['new']);
      await tester.pump();
      expect(ids(), ['self', 'new']);
      await room.refreshRoomState(); // HTTP still reports the departed ID.
      expect(ids(), ['self', 'new']);
      api.ids = ['new'];
      await room.refreshRoomState();
      expect(room.members.last.isHost, isTrue);
      expect(room.members.last.isHostMuted, isTrue);
      await room.leaveRoom();
    },
  );

  testWidgets(
    'only a new remote ID refreshes roles and late HTTP cannot overwrite the new role',
    (tester) async {
      await room.initialize();
      await room.enterSpaceVoice(_admit);
      media.emit(['old']);
      await tester.pump();
      final held = api.holdNext = Completer<void>();
      final pending = room.refreshRoomState();
      final before = api.requests;
      api.ids = ['new'];
      media.emit(['new']);
      media.emit(['new']);
      media.emit(['new']);
      await tester.pump();
      expect(api.requests, before + 1);
      expect(ids(), ['self', 'new']);
      expect(room.members.last.isHost, isTrue);
      held.complete();
      await pending;
      expect(room.members.last.isHost, isTrue);
      await room.leaveRoom();
    },
  );

  testWidgets(
    'same nickname is not an identity, an empty roster is authoritative only for that call',
    (tester) async {
      await room.initialize();
      await room.enterSpaceVoice(_admit);
      media.emit(['old', 'other']);
      await tester.pump();
      expect(ids(), unorderedEquals(['self', 'old', 'other']));
      media.emit([]);
      await tester.pump();
      expect(ids(), ['self']);
      await room.leaveRoom();
      media.emit(['late']);
      await tester.pump();
      expect(ids(), isEmpty);
      api.ids = ['next'];
      await room.enterSpaceVoice(_admit);
      await tester.pump();
      expect(ids(), ['self', 'next']);
      media.emit([]);
      await tester.pump();
      expect(ids(), ['self']);
      await room.leaveRoom();
    },
  );
}
