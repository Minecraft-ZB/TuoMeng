import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/livekit_microphone.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';

class _Sender extends Fake implements rtc.RTCRtpSender {
  @override
  String get senderId => 'microphone';
  @override
  rtc.MediaStreamTrack? track;
  bool fail = false;
  bool ignoreUpdate = false;
  int nativeBitrate = 48000;
  int reads = 0;
  int? emptyRead;
  @override
  final parameters = rtc.RTCRtpParameters(
    encodings: [rtc.RTCRtpEncoding(ssrc: 0, maxBitrate: 48000)],
  );
  final updates = <int?>[];
  @override
  Future<bool> setParameters(rtc.RTCRtpParameters params) async {
    updates.add(params.encodings!.single.maxBitrate);
    return !fail;
  }

  Completer<void>? wait;
  final replacing = Completer<void>();
  final writing = Completer<void>();

  @override
  Future<void> replaceTrack(rtc.MediaStreamTrack? next) async {
    expect(next!.enabled, isFalse);
    if (!replacing.isCompleted) replacing.complete();
    await wait?.future;
    if (fail) throw StateError('replace failed');
    track = next;
  }
}

class _Transceiver extends Fake implements rtc.RTCRtpTransceiver {
  @override
  final _Sender sender = _Sender();
}

class _Publication extends Fake
    implements lk.LocalTrackPublication<lk.LocalAudioTrack> {
  _Publication(this.track);
  @override
  String get sid => 'mic-pub';
  @override
  final lk.LocalAudioTrack track;
}

class _Participant extends Fake implements lk.LocalParticipant {
  _Publication? publication;
  final transceiver = _Transceiver();
  @override
  Future<void> removePublishedTrack(String trackSid, {bool notify = true}) async {
    final old = publication!;
    expect(old.sid, trackSid);
    publication = null;
    await old.track.dispose();
  }

  @override
  _Publication? getTrackPublicationBySource(lk.TrackSource source) =>
      publication;

  @override
  Future<_Publication> publishAudioTrack(
    lk.LocalAudioTrack track, {
    lk.AudioPublishOptions? publishOptions,
  }) async {
    expect(track.mediaStreamTrack.enabled, isFalse);
    await track.start();
    track.lastPublishOptions = publishOptions;
    track.transceiver = transceiver;
    transceiver.sender.track = track.mediaStreamTrack;
    transceiver.sender.nativeBitrate = publishOptions!.encoding!.maxBitrate;
    return publication = _Publication(track);
  }
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const rtcChannel = MethodChannel('FlutterWebRTC.Method');
  const peerEvents = MethodChannel('FlutterWebRTC/peerConnectionEventtest-pc');
  const liveKitChannel = MethodChannel('livekit_client');
  const before = lk.AudioCaptureOptions(stopAudioCaptureOnMute: false);
  const after = lk.AudioCaptureOptions(
    echoCancellation: false,
    noiseSuppression: false,
    autoGainControl: false,
    stopAudioCaptureOnMute: false,
    deviceId: 'usb',
  );
  late _Participant local;
  late rtc.RTCPeerConnection peer;
  late LiveKitMicrophone mic;
  late List<Map<String, dynamic>> captures;
  late List<String> stopped;
  late bool rejectSettings;

  setUp(() async {
    local = _Participant();
    mic = LiveKitMicrophone(local, windows: true, publisher: () => peer);
    captures = [];
    stopped = [];
    rejectSettings = false;
    // Exercise real LiveKit track creation and Flutter WebRTC constraint
    // serialization, stubbing the hardware boundary and the room sender.
    messenger.setMockMethodCallHandler(peerEvents, (call) async => null);
    messenger.setMockMethodCallHandler(rtcChannel, (call) async {
      if (call.method == 'createPeerConnection') {
        return {'peerConnectionId': 'test-pc'};
      }
      final sender = local.transceiver.sender;
      if (call.method == 'getSenders') {
        sender.reads++;
        if (sender.reads == sender.emptyRead) return {'senders': []};
        // The real Windows map contains post-negotiation SSRC and video
        // defaults. The cached transceiver above still has SSRC zero.
        return {
          'senders': [
            {
              'senderId': sender.senderId,
              'ownsTrack': true,
              'track': {
                'id': sender.track!.id,
                'enabled': sender.track!.enabled,
                'kind': 'audio',
                'label': 'audio',
              },
              'rtpParameters': {
                'rtcp': {'cname': 'mic', 'reducedSize': true},
                'headerExtensions': [],
                'codecs': [],
                'encodings': [
                  {
                    'ssrc': 42123,
                    'active': sender.track!.enabled,
                    'maxBitrate': sender.nativeBitrate,
                    'maxFramerate': 0,
                    'minBitrate': 0,
                    'scaleResolutionDownBy': 1.0,
                    'scalabilityMode': '',
                    'priority': 'low',
                    'networkPriority': 'low',
                  },
                ],
              },
            },
          ],
        };
      }
      if (call.method == 'rtpSenderSetParameters') {
        expect(call.arguments['peerConnectionId'], 'test-pc');
        expect(call.arguments['rtpSenderId'], sender.senderId);
        final params = call.arguments['parameters'];
        final value = params['encodings'].single['maxBitrate'] as int;
        if (params.length == 1) {
          expect(params, {
            'encodings': [
              {'maxBitrate': value},
            ],
          });
        } else {
          expect(params['encodings'].single['ssrc'], 42123);
        }
        sender.updates.add(value);
        if (!sender.writing.isCompleted) sender.writing.complete();
        await sender.wait?.future;
        if (!sender.fail && !sender.ignoreUpdate) sender.nativeBitrate = value;
        return {'result': !sender.fail};
      }
      if (call.method == 'getUserMedia') {
        final options = <String, dynamic>{};
        for (final entry
            in call.arguments['constraints']['audio']['optional']) {
          options.addAll(Map<String, dynamic>.from(entry));
        }
        captures.add(options);
        return {
          'streamId': 'stream-${captures.length}',
          'audioTracks': [
            {
              'id': 'mic-${captures.length}',
              'label': 'Microphone',
              'kind': 'audio',
              'enabled': true,
              'settings': {
                ...options,
                if (rejectSettings) 'echoCancellation': true,
              },
            },
          ],
        };
      }
      if (call.method == 'trackDispose') stopped.add(call.arguments['trackId']);
      return null;
    });
    peer = await rtc.createPeerConnection({});
  });

  tearDown(() async {
    mic.close();
    await local.publication?.track.dispose();
    await peer.dispose();
    messenger.setMockMethodCallHandler(peerEvents, null);
    messenger.setMockMethodCallHandler(rtcChannel, null);
    messenger.setMockMethodCallHandler(liveKitChannel, null);
  });

  test('legacy profiles retain the SDK default and save a new limit', () {
    const old = UserProfileSettings(clientId: 'existing');
    for (final data in [
      {},
      {'voiceQuality': 'unknown'},
    ]) {
      final prefs = UserProfileSettings.fromJson(
        Map<String, dynamic>.from(data),
        fallbackClientId: 'existing',
      );
      expect(prefs.voiceQuality, VoiceQuality.standard);
      expect(
        microphonePublishOptions(prefs.voiceQuality).encoding,
        lk.AudioEncoding.presetMusic,
      );
    }
    for (final q in VoiceQuality.values) {
      final data = old.copyWith(voiceQuality: q).toJson();
      expect(
        UserProfileSettings.fromJson(
          data,
          fallbackClientId: 'old',
        ).voiceQuality,
        q,
      );
    }
  });

  test(
    'quality affects publication and the current sender without unmuting',
    () async {
      await mic.setVoiceQuality(VoiceQuality.economy);
      expect(captures, isEmpty);
      await mic.apply(true, before);
      final track = local.publication!.track;
      final sender = local.transceiver.sender;
      expect(track.lastPublishOptions!.encoding!.maxBitrate, 24000);
      expect(track.lastPublishOptions!.dtx, isTrue);
      expect(track.lastPublishOptions!.red, isFalse);
      await mic.setVoiceQuality(VoiceQuality.high);
      expect(sender.updates, [96000]);
      expect(track.lastPublishOptions!.encoding!.maxBitrate, 96000);
      await mic.apply(false, before);
      await mic.setVoiceQuality(VoiceQuality.standard);
      expect(sender.updates, [96000, 48000]);
      expect(sender.reads, 4);
      expect(sender.nativeBitrate, 48000);
      expect(sender.parameters.encodings!.single.ssrc, 42123);
      expect(sender.parameters.encodings!.single.active, isFalse);
      expect(sender.track!.enabled, isFalse);
      expect(captures, hasLength(1));
    },
  );

  for (final windows in [true, false]) {
    test(
      '320 kbps is a real sender cap on ${windows ? "Windows" : "mobile"}',
      () async {
        mic = LiveKitMicrophone(local, windows: windows, publisher: () => peer);
        await mic.setVoiceQuality(VoiceQuality.maximum);
        await mic.apply(true, before);
        final track = local.publication!.track;
        final sender = local.transceiver.sender;
        expect(track.lastPublishOptions!.encoding!.maxBitrate, 320000);
        expect(track.lastPublishOptions!.dtx, isTrue);
        for (final q in [
          VoiceQuality.enhanced,
          VoiceQuality.ultra,
          VoiceQuality.maximum,
        ]) {
          await mic.setVoiceQuality(q);
        }
        expect(sender.updates, [128000, 192000, 320000]);
        expect(sender.parameters.encodings!.single.maxBitrate, 320000);
        expect(track.lastPublishOptions!.encoding!.maxBitrate, 320000);
        expect(captures, hasLength(1));
      },
    );
  }

  test('Windows can restore the old choice after a lost readback', () async {
    await mic.apply(true, before);
    final sender = local.transceiver.sender;
    sender.emptyRead = 2;
    await expectLater(mic.setVoiceQuality(VoiceQuality.high), throwsStateError);
    expect(sender.nativeBitrate, 96000);
    await mic.setVoiceQuality(VoiceQuality.standard);
    expect(sender.updates, [96000, 48000]);
    expect(sender.nativeBitrate, 48000);
    expect(sender.reads, 4);
  });

  test('mute takes effect while a Windows bitrate write is pending', () async {
    await mic.apply(true, before);
    final sender = local.transceiver.sender;
    sender.wait = Completer();
    final update = mic.setVoiceQuality(VoiceQuality.economy);
    await sender.writing.future;
    final mute = mic.apply(false, before);
    expect(sender.track!.enabled, isFalse);
    sender.wait!.complete();
    await Future.wait([update, mute]);
    expect(sender.nativeBitrate, 24000);
    expect(sender.track!.enabled, isFalse);
    expect(local.publication!.track.muted, isTrue);
    expect(captures, hasLength(1));
  });

  test(
    'a successful Windows reply with unchanged native bitrate is not saved',
    () async {
      await mic.apply(true, before);
      final sender = local.transceiver.sender;
      sender.ignoreUpdate = true;
      await expectLater(
        mic.setVoiceQuality(VoiceQuality.high),
        throwsStateError,
      );
      expect(sender.reads, 2);
      expect(sender.parameters.encodings!.single.maxBitrate, 48000);
      expect(
        local.publication!.track.lastPublishOptions!.encoding!.maxBitrate,
        48000,
      );
      sender.ignoreUpdate = false;
      await mic.setVoiceQuality(VoiceQuality.high);
      expect(sender.updates, [96000, 96000]);
      expect(sender.nativeBitrate, 96000);
    },
  );

  test(
    'a rejected bitrate retains the previous choice and allows a retry',
    () async {
      await mic.apply(true, before);
      final sender = local.transceiver.sender;
      sender.fail = true;
      await expectLater(
        mic.setVoiceQuality(VoiceQuality.high),
        throwsStateError,
      );
      expect(sender.parameters.encodings!.single.maxBitrate, 48000);
      expect(
        local.publication!.track.lastPublishOptions!.encoding!.maxBitrate,
        48000,
      );
      sender.fail = false;
      await mic.setVoiceQuality(VoiceQuality.high);
      expect(sender.updates, [96000, 96000]);
      expect(sender.track!.enabled, isTrue);
    },
  );

  test(
    'Windows sends changed settings to a new source on the same sender',
    () async {
      await mic.apply(true, before);
      final original = local.publication;
      await mic.apply(true, after, forceRestart: true);
      await mic.apply(true, after);
      expect(local.publication, same(original));
      expect(captures, hasLength(2));
      expect(captures.last['sourceId'], 'usb');
      expect(captures.last['echoCancellation'], false);
      expect(captures.last['noiseSuppression'], false);
      expect(captures.last['autoGainControl'], false);
      expect(local.transceiver.sender.track!.id, 'mic-2');
      expect(local.transceiver.sender.track!.enabled, isTrue);
      expect(stopped, contains('mic-1'));
    },
  );

  test('no capture or unmute on muted changes until explicit unmute', () async {
    await mic.apply(false, before);
    expect(captures, isEmpty);
    await mic.apply(true, before);
    await mic.apply(false, after, forceRestart: true);
    expect(captures, hasLength(1));
    expect(local.transceiver.sender.track!.enabled, isFalse);
    await mic.apply(true, after);
    expect(local.transceiver.sender.track!.id, 'mic-2');
    expect(local.transceiver.sender.track!.enabled, isTrue);
  });

  test('mute while replacing disables old and new media immediately', () async {
    await mic.apply(true, before);
    final sender = local.transceiver.sender;
    sender.wait = Completer();
    final update = mic.apply(true, after);
    await sender.replacing.future;
    final mute = mic.apply(false, after);
    expect(sender.track!.enabled, isFalse);
    sender.wait!.complete();
    await Future.wait([update, mute]);
    expect(sender.track!.enabled, isFalse);
    expect(local.publication!.track.muted, isTrue);
  });

  test(
    'mismatched processing flags and failed replacements keep working source',
    () async {
      await mic.apply(true, before);
      final sender = local.transceiver.sender;
      rejectSettings = true;
      await expectLater(mic.apply(true, after), throwsStateError);
      rejectSettings = false;
      sender.fail = true;
      await expectLater(mic.apply(true, after), throwsStateError);
      expect(stopped, containsAll(['mic-2', 'mic-3']));
      expect(sender.track!.id, 'mic-1');
      expect(sender.track!.enabled, isTrue);
      expect(local.publication!.track.currentOptions, same(before));
      sender.fail = false;
      await mic.apply(true, after);
      expect(sender.track!.id, 'mic-4');
    },
  );

  test('mobile detects a write ignored by the native sender', () async {
    mic = LiveKitMicrophone(local, windows: false, publisher: () => peer);
    await mic.apply(true, before);
    final sender = local.transceiver.sender..ignoreUpdate = true;
    await expectLater(mic.setVoiceQuality(VoiceQuality.high), throwsStateError);
    expect(sender.reads, 2);
    expect(sender.parameters.encodings!.single.maxBitrate, 48000);
    expect(local.publication!.track.lastPublishOptions!.encoding!.maxBitrate, 48000);
    sender.ignoreUpdate = false;
    await mic.setVoiceQuality(VoiceQuality.standard);
    expect(sender.reads, 4);
  });

  test('quick focus gain or route refresh cannot cancel recorder release', () async {
    mic = LiveKitMicrophone(local, windows: false, publisher: () => peer);
    await mic.apply(true, before);
    await Future.wait([
      mic.apply(false, before, forceRestart: true),
      mic.apply(true, before),
    ]);
    expect(stopped, contains('mic-1'));
    expect(captures, hasLength(2));
    await Future.wait([
      mic.apply(false, before, forceRestart: true),
      mic.apply(false, before),
    ]);
    expect(local.publication, isNull);
    expect(stopped, contains('mic-2'));
    expect(captures, hasLength(2));
  });

  test('only a hard interruption relinquishes an already muted recorder', () async {
    var allowed = true;
    mic = LiveKitMicrophone(local, windows: false, publisher: () => peer, canEnable: () => allowed);
    await mic.apply(true, before);
    await mic.apply(false, before);
    expect(local.publication, isNotNull);
    await mic.apply(false, before, forceRestart: true);
    expect(local.publication, isNull);
    expect(stopped, contains('mic-1'));
    allowed = false;
    await mic.apply(true, before);
    expect(captures, hasLength(1));
    allowed = true;
    await mic.apply(true, before);
    expect(captures, hasLength(2));
  });

  test(
    'mobile uses native live processing without reopening the microphone',
    () async {
      mic = LiveKitMicrophone(local, windows: false, publisher: () => peer);
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(liveKitChannel, (call) async {
        calls.add(call);
        return {'code': 'applied'};
      });
      await mic.apply(true, before);
      await mic.apply(true, after);
      await mic.setVoiceQuality(VoiceQuality.economy);
      expect(local.transceiver.sender.updates, [24000]);
      expect(local.transceiver.sender.reads, 2);
      expect(calls.single.method, 'setAudioProcessingOptions');
      expect(calls.single.arguments['trackId'], 'mic-1');
      expect(calls.single.arguments['echoCancellation'], false);
      expect(captures, hasLength(1));
    },
  );
}
