import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';

class _AudioSource extends Fake implements rtc.MediaStreamTrack {
  _AudioSource(this.id);

  @override
  final String id;
  @override
  String get kind => 'audio';
  @override
  bool enabled = true;
}

class _Remote extends Fake implements lk.RemoteAudioTrack {
  _Remote(String id) : mediaStreamTrack = _AudioSource(id);

  @override
  final rtc.MediaStreamTrack mediaStreamTrack;
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  test(
    'individual gain reaches the WebRTC boundary and deafen overrides it',
    () async {
      const channel = MethodChannel('FlutterWebRTC.Method');
      final sent = <(String, double)>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setVolume') {
          sent.add((
            call.arguments['trackId'] as String,
            call.arguments['volume'] as double,
          ));
        }
        return null;
      });
      final media = RealLiveKitAdapter();
      addTearDown(() async {
        await media.dispose();
        messenger.setMockMethodCallHandler(channel, null);
      });

      Future<void> listen(double volume, {bool deafened = false}) async {
        await media.applyRemoteVolumes(
          participantVolumes: {'peer': volume, 'other': 0.45},
          deafened: deafened,
        );
        // Apply to freshly subscribed tracks using the actual Helper.setVolume
        // MethodChannel. No OS audio devices or live connections are needed.
        await media.applySingleRemoteTrackVolume('peer', _Remote('track-a'));
        await media.applySingleRemoteTrackVolume('other', _Remote('track-b'));
      }

      await listen(2.0);
      await listen(2.0, deafened: true);
      await listen(2.0);
      await listen(1.0);
      await listen(3.5);
      await listen(-1);
      expect(sent, [
        ('track-a', 2.0),
        ('track-b', 0.45),
        ('track-a', 0.0),
        ('track-b', 0.0),
        ('track-a', 2.0),
        ('track-b', 0.45),
        ('track-a', 1.0),
        ('track-b', 0.45),
        ('track-a', 2.0),
        ('track-b', 0.45),
        ('track-a', 0.0),
        ('track-b', 0.45),
      ]);
    },
  );

  test('zero closes the remote track even if the first native gain fails',
      () async {
    const channel = MethodChannel('FlutterWebRTC.Method');
    final media = RealLiveKitAdapter();
    final remote = _Remote('changing-track');
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setVolume' && calls++ == 0) {
        throw PlatformException(code: 'lost device');
      }
      return null;
    });
    addTearDown(() async {
      await media.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
    Future<void> set(double v, {bool deafen = false}) async {
      await media.applyRemoteVolumes(
          participantVolumes: {'peer': v}, deafened: deafen);
      await media.applySingleRemoteTrackVolume('peer', remote);
    }
    await set(0);
    expect(remote.mediaStreamTrack.enabled, false);
    expect(calls, 2);
    await set(1, deafen: true);
    expect(remote.mediaStreamTrack.enabled, false);
    await set(0.4);
    expect(remote.mediaStreamTrack.enabled, true);
  });

  test('room member copies keep a boosted listening volume in range', () {
    const peer = RoomMemberView(
      participantId: 'p',
      nickname: '小满',
      role: 'member',
      isLocal: false,
      isSpeaking: false,
      isMuted: false,
      isHostMuted: false,
      isDeafened: false,
      inputMode: VoiceInputMode.vad,
      volume: 1.75,
    );
    expect(peer.copyWith(isSpeaking: true).volume, 1.75);
    expect(peer.copyWith(volume: 3).volume, 2.0);
    expect(peer.copyWith(volume: double.nan).volume, 1.0);
  });
}
