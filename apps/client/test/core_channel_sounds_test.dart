import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/channel_sounds.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/member_latency.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Media extends RealLiveKitAdapter {
  bool fail = false;
  final phases = StreamController<RoomConnectionPhase>.broadcast();
  final peers =
      StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();
  final messages = StreamController<LiveKitDataMessage>.broadcast();
  final metrics = StreamController<NetworkMetricsSnapshot>.broadcast();
  final latency = <({List<int> bytes, bool reliable})>[];
  @override
  bool canShareLatency = true;
  @override
  Stream<NetworkMetricsSnapshot> get networkMetricsStream => metrics.stream;
  final sent = <MemberStateSyncPayload>[];
  final mixes = <Map<String, double>>[];
  Completer<void>? applyingMix;

  @override
  Stream<LiveKitDataMessage> get dataMessagesStream => messages.stream;

  @override
  Future<void> publishData({
    required String topic,
    required List<int> payload,
    bool reliable = true,
  }) async {
    if (topic == MemberStateSyncPayload.topic) {
      sent.add(MemberStateSyncPayload.tryDecodeBytes(payload)!);
    }
    if (topic == MemberLatency.topic) {
      latency.add((bytes: payload, reliable: reliable));
    }
  }

  @override
  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  }) async {
    mixes.add(Map.of(participantVolumes));
    await applyingMix?.future;
  }

  void state({
    required bool muted,
    String sender = 'a',
    String claimed = 'a',
    bool manual = true,
    bool deaf = false,
    VoiceInputMode mode = VoiceInputMode.vad,
  }) {
    messages.add(
      LiveKitDataMessage(
        topic: MemberStateSyncPayload.topic,
        senderIdentity: sender,
        data: MemberStateSyncPayload(
          senderId: claimed,
          muted: muted,
          deafened: deaf,
          inputMode: mode,
          micChangedByUser: manual,
        ).encodeBytes(),
      ),
    );
  }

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
    await messages.close();
    await metrics.close();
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

  test('all packaged channel cues contain different PCM audio', () async {
    final samples = <Uint8List>[];
    for (final cue in ChannelCue.values) {
      final wave = await rootBundle.load('assets/sounds/${cue.name}.wav');
      final bytes = Uint8List.sublistView(wave);
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(bytes.sublist(8, 12)), 'WAVE');
      expect(wave.getUint16(20, Endian.little), 1);
      expect(bytes.skip(44).any((value) => value != 0), isTrue);
      for (final other in samples) {
        expect(bytes, isNot(orderedEquals(other)));
      }
      samples.add(bytes);
    }
  });

  testWidgets('only an established call plays local entry and exit once', (
    tester,
  ) async {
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

  testWidgets('latency shares muted and host-muted readings without mic cues', (
    tester,
  ) async {
    await controller.initialize();
    await controller.enterSpaceVoice(
      () async => (await _admit()).copyWith(isHostMuted: true),
      startMuted: true,
    );
    await tester.pump();
    expect(controller.isHostMuted, isTrue);
    expect(controller.members.map((m) => m.rttMs), [null, null]);
    final sentBefore = media.sent.length;
    media.metrics.add(const NetworkMetricsSnapshot(rttMs: 44));
    media.metrics.add(const NetworkMetricsSnapshot(rttMs: 43));
    await tester.pump();
    expect(media.latency.single.reliable, isFalse);
    final data = jsonDecode(utf8.decode(media.latency.single.bytes)) as Map;
    expect(data['senderId'], 'self');
    expect(data['rttMs'], 44);
    expect(controller.members.map((m) => m.rttMs), [43, null]);
    expect(controller.members.first.copyWith(volume: 2).rttMs, 43);
    void report(String id, {int seq = 1, int value = 67}) {
      media.messages.add(
        LiveKitDataMessage(
          topic: MemberLatency.topic,
          senderIdentity: id,
          data: utf8.encode(
            jsonEncode({'senderId': id, 'rttMs': value, 'seq': seq}),
          ),
        ),
      );
    }

    media.state(muted: true, manual: false);
    report('self');
    report('outsider');
    report('a');
    await tester.pump();
    expect(controller.members.map((m) => m.rttMs), [43, 67]);
    expect(controller.members.last.isMuted, isTrue);
    expect(media.sent.length, sentBefore);
    await tester.pump(MemberLatency.interval);
    expect(cues, [ChannelCue.join]);

    // Text mute removes the LiveKit data grant, but local stats still work.
    media.canShareLatency = false;
    media.metrics.add(const NetworkMetricsSnapshot(rttMs: 38));
    media.roster(['a', 'outsider']);
    await tester.pump();
    expect(media.latency.length, 1);
    expect(controller.members.first.rttMs, 38);
    expect(controller.members.last.rttMs, isNull);
    media.roster(['outsider']);
    media.roster(['a']);
    await tester.pump();
    expect(controller.members.last.rttMs, isNull);
    report('a', seq: 2);
    await tester.pump();
    expect(controller.members.last.rttMs, 67);
    media.phases.add(RoomConnectionPhase.reconnecting);
    await tester.pump();
    media.metrics.add(const NetworkMetricsSnapshot(rttMs: 21));
    report('a', seq: 3);
    await tester.pump();
    expect(controller.members.map((m) => m.rttMs), [null, null]);
    media.phases.add(RoomConnectionPhase.connected);
    await tester.pump();
    expect(controller.members.map((m) => m.rttMs), [null, null]);
    media.metrics.add(const NetworkMetricsSnapshot(rttMs: 17));
    report('a', seq: 4);
    await tester.pump();
    expect(controller.networkMetrics.rttMs, 17);
    expect(controller.members.map((m) => m.rttMs), [17, 67]);
    await tester.pump(MemberLatency.lifetime);
    expect(controller.networkMetrics.rttMs, isNull);
    expect(controller.members.map((m) => m.rttMs), [null, null]);
    await controller.leaveRoom();
  });

  testWidgets(
    'group changes coalesce, brief reconnects and repeated rosters stay silent',
    (tester) async {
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
      expect(cues.length, 4);
      expect(cues.last, ChannelCue.deafenOn);
    },
  );

  testWidgets(
    'manual mic and headphone cues are distinct, PTT and disabled cues stay silent',
    (tester) async {
      await controller.initialize();
      await controller.enterSpaceVoice(_admit);
      await tester.pump();
      expect(media.sent.last.micChangedByUser, isFalse);
      await controller.toggleMute();
      expect(media.sent.last.micChangedByUser, isTrue);
      await controller.setManualMuted(true);
      await controller.toggleMute();
      await controller.toggleDeafen();
      expect(media.sent.last.micChangedByUser, isFalse);
      await controller.toggleDeafen();
      await controller.setInputMode(VoiceInputMode.ptt);
      await controller.setManualPttHeld(true);
      await controller.setManualPttHeld(false);
      await controller.toggleMute();
      expect(media.sent.last.micChangedByUser, isFalse);
      await controller.setInputMode(VoiceInputMode.vad);
      await controller.setChannelSoundsEnabled(false);
      await controller.toggleMute();
      expect(media.sent.last.micChangedByUser, isTrue);
      await controller.toggleDeafen();
      await controller.toggleDeafen();
      await controller.leaveRoom();
      expect(cues, [
        ChannelCue.join,
        ChannelCue.micOff,
        ChannelCue.micOn,
        ChannelCue.deafenOn,
        ChannelCue.deafenOff,
      ]);
    },
  );

  testWidgets(
    'peer cues validate sender and ignore snapshots, duplicate events, PTT, deafen and reconnect',
    (tester) async {
      await controller.initialize();
      await controller.enterSpaceVoice(_admit);
      await tester.pump(const Duration(seconds: 1));
      media.state(muted: false, manual: false);
      media.state(muted: true, sender: 'a', claimed: 'other');
      media.state(muted: true, sender: 'other');
      media.state(muted: true, sender: 'other', claimed: 'other');
      await tester.pump();
      expect(controller.members.last.isMuted, isFalse);
      media.state(muted: true);
      media.state(muted: true);
      media.state(muted: false);
      media.state(muted: true, mode: VoiceInputMode.ptt);
      media.state(muted: false, mode: VoiceInputMode.ptt);
      media.state(muted: true, deaf: true);
      media.state(muted: false, manual: false);
      await tester.pump();
      expect(cues, [
        ChannelCue.join,
        ChannelCue.peerMicOff,
        ChannelCue.peerMicOn,
      ]);
      await controller.toggleDeafen();
      media.state(muted: true);
      await tester.pump();
      await controller.toggleDeafen();
      media.phases.add(RoomConnectionPhase.reconnecting);
      await tester.pump();
      media.state(muted: false);
      await tester.pump();
      media.phases.add(RoomConnectionPhase.connected);
      await tester.pump();
      media.roster(['a']);
      media.state(muted: true, manual: false);
      await tester.pump(const Duration(seconds: 1));
      expect(cues.skip(3), [ChannelCue.deafenOn, ChannelCue.deafenOff]);
      await controller.leaveRoom();
    },
  );

  testWidgets(
    'member volume updates before native completion and preserves the other mix',
    (tester) async {
      await controller.initialize();
      await controller.enterSpaceVoice(_admit);
      media.roster(['a', 'b']);
      await tester.pump();
      await controller.setMemberVolume('b', .75);
      media.applyingMix = Completer<void>();
      double? notified;
      controller.addListener(() {
        if (controller.isInRoom) {
          notified = controller.members
              .firstWhere((m) => m.participantId == 'a')
              .volume;
        }
      });
      final pending = controller.setMemberVolume('a', .32);
      expect(notified, .32);
      expect(media.mixes.last, {'a': .32, 'b': .75});
      media.applyingMix!.complete();
      await pending;
      await controller.leaveRoom();
    },
  );

  testWidgets(
    'old profiles default on; switching off is durable and cancels pending cues',
    (tester) async {
      expect(
        UserProfileSettings.fromJson(
          {},
          fallbackClientId: 'old',
        ).channelSoundsEnabled,
        isTrue,
      );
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
      expect(
        UserProfileSettings.fromJson(
          saved,
          fallbackClientId: 'old',
        ).channelSoundsEnabled,
        isFalse,
      );
    },
  );

  test('cue failures do not escape into the call lifecycle', () async {
    final sounds = ChannelSounds(
      play: (_) async => throw StateError('output missing'),
    );
    sounds.entered([], audible: true);
    sounds.left(audible: true);
    await Future<void>.delayed(Duration.zero);
  });
}
