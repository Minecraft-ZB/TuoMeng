import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/livekit_microphone.dart';

const _options = lk.AudioCaptureOptions(stopAudioCaptureOnMute: false);

class _Input extends Fake implements rtc.MediaStreamTrack {
  @override
  String id = 'input';
  @override
  bool enabled = true;
}

class _Sender extends Fake implements rtc.RTCRtpSender {
  @override
  String senderId = 'sender';
  @override
  final _Input track = _Input();
}

class _Peer extends Fake implements rtc.RTCPeerConnection {
  final sender = _Sender();
  bool detached = false;
  Completer<void>? paused;
  @override
  Future<List<rtc.RTCRtpSender>> getSenders() async {
    await paused?.future;
    return detached ? [] : [sender];
  }
}

class _Track extends Fake implements lk.LocalAudioTrack {
  @override
  bool muted = false;
  @override
  bool isActive = true;
  @override
  final mediaStreamTrack = _Input();
  @override
  final sender = _Sender();
  @override
  lk.AudioCaptureOptions get currentOptions => _options;
  @override
  Future<bool> mute({bool stopOnMute = true}) async => muted = true;
}

class _Publication extends Fake
    implements lk.LocalTrackPublication<lk.LocalAudioTrack> {
  @override
  final _Track track = _Track();
  @override
  String get sid => 'publication';
}

class _Local extends Fake implements lk.LocalParticipant {
  _Publication? publication = _Publication();
  final removing = Completer<void>();
  final release = Completer<void>();
  @override
  _Publication? getTrackPublicationBySource(lk.TrackSource source) =>
      publication;
  @override
  Future<void> removePublishedTrack(
    String trackSid, {
    bool notify = true,
  }) async {
    expect(trackSid, 'publication');
    expect(publication!.track.mediaStreamTrack.enabled, isFalse);
    publication = null;
    removing.complete();
    await release.future;
  }
}

void main() {
  late _Local local;
  late _Peer peer;
  late LiveKitMicrophone mic;
  late bool permitted;
  setUp(() async {
    local = _Local();
    peer = _Peer();
    permitted = true;
    mic = LiveKitMicrophone(
      local,
      windows: true,
      publisher: () => peer,
      canEnable: () => permitted,
    );
    await mic.apply(true, _options);
  });
  tearDown(() => mic.close());

  for (final windows in [true, false]) {
    test(
      'healthy flags do not conceal a proven stall, pending repair yields to mute windows=$windows',
      () async {
        mic.close();
        local = _Local();
        mic = LiveKitMicrophone(
          local,
          windows: windows,
          publisher: () => peer,
          canEnable: () => permitted,
        );
        await mic.apply(true, _options);
        expect(await mic.needsRecovery(), isFalse);
        final track = local.publication!.track;
        expect(mic.prepareRepublish(_Track()), false);
        expect(mic.prepareRepublish(track), true);
        final repair = mic.apply(true, _options, forceRestart: true);
        await local.removing.future;
        final mute = mic.apply(false, _options);
        local.release.complete();
        await Future.wait([repair, mute]);
        expect(track.mediaStreamTrack.enabled, false);
        expect(local.publication, isNull);
      },
    );
  }

  test(
    'quiet but live audio needs no action; native disable and loss are detected',
    () async {
      expect(await mic.needsRecovery(), isFalse);
      peer.sender.track.enabled = false;
      expect(await mic.needsRecovery(), isTrue);
      peer.sender.track.enabled = true;
      peer.detached = true;
      expect(await mic.needsRecovery(), isTrue);
      local.publication = null;
      expect(await mic.needsRecovery(), isTrue);
      permitted = false;
      expect(await mic.needsRecovery(), isNull);
    },
  );

  test('a mute during a pending native read cancels recovery', () async {
    peer.paused = Completer();
    peer.detached = true;
    final check = mic.needsRecovery();
    await mic.apply(false, _options);
    peer.paused!.complete();
    expect(await check, isNull);
    expect(await mic.needsRecovery(), isNull);
    expect(local.publication!.track.mediaStreamTrack.enabled, isFalse);
  });

  test(
    'a mute during a detached sender handoff prevents opening any replacement',
    () async {
      peer.detached = true;
      expect(await mic.needsRecovery(), isTrue);
      final repair = mic.apply(true, _options, forceRestart: true);
      await local.removing.future;
      final mute = mic.apply(false, _options);
      local.release.complete();
      await Future.wait([repair, mute]);
      expect(local.publication, isNull);
      expect(await mic.needsRecovery(), isNull);
    },
  );

  test(
    'a remote mute, an expired permission or a closed room never trigger a repair',
    () async {
      local.publication!.track.muted = true;
      expect(await mic.needsRecovery(), isNull);
      local.publication!.track.muted = false;
      peer.detached = true;
      permitted = false;
      expect(await mic.needsRecovery(), isNull);
      permitted = true;
      mic.close();
      expect(await mic.needsRecovery(), isNull);
    },
  );
}
