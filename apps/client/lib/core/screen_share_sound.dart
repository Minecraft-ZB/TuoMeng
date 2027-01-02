import 'dart:convert';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'diagnostics.dart';

typedef DisplayRoomFactory = Future<lk.Room> Function(String trackId);

bool _matches(String? metadata, String key, Object expected) {
  if (metadata == null || metadata.isEmpty) return false;
  try {
    final map = jsonDecode(metadata);
    return map is Map && map[key] == expected;
  } on FormatException {
    return false;
  }
}

bool supportsSeparateSound(String? metadata) =>
    _matches(metadata, 'shareVersion', 2);

bool ownsSeparateSound(String owner, String identity, String? metadata) =>
    owner.isNotEmpty &&
    identity == '$owner.display-audio' &&
    _matches(metadata, 'displayAudioOf', owner);

/// Android has a single microphone per WebRTC audio module. The playback
/// stream already exists and has its own factory: starting the SDK's default
/// LocalAudioTrack would also reopen/reconfigure the call microphone.
class _PlaybackTrack extends lk.LocalAudioTrack {
  _PlaybackTrack(rtc.MediaStream stream, rtc.MediaStreamTrack track)
    // ignore: invalid_use_of_internal_member
    : super(
        lk.TrackSource.screenShareAudio,
        stream,
        track,
        const lk.AudioCaptureOptions(),
      );

  @override
  Future<void> startCapture() async {}
}

Future<List<lk.LocalTrack>> createPlaybackTracks(
  lk.ScreenShareCaptureOptions options,
) async {
  // ignore: invalid_use_of_internal_member
  final stream = await lk.LocalTrack.createStream(options);
  final video = stream.getVideoTracks().firstOrNull;
  final audio = stream.getAudioTracks().firstOrNull;
  if (video == null) {
    await stream.dispose();
    throw StateError('No display track');
  }
  // LocalTrack.dispose disposes the entire MediaStream. Never give the
  // auxiliary audio participant ownership of the screen's video stream.
  rtc.MediaStream? holder;
  if (audio != null) {
    try {
      holder = await rtc.createLocalMediaStream('display-playback');
      await holder.addTrack(audio, addToNative: false);
    } catch (_) {
      await holder?.dispose();
      holder = null;
      await audio.stop();
    }
  }
  return [
    // ignore: invalid_use_of_internal_member
    lk.LocalVideoTrack(lk.TrackSource.screenShareVideo, stream, video, options),
    if (audio != null && holder != null) _PlaybackTrack(holder, audio),
  ];
}

/// Android playback sound uses a separate, publish-only participant signed
/// by the room service. Its only track is never attached to the voice peer.
class DisplaySoundRoom {
  DisplaySoundRoom(this.voice, this.room, this.allowed);
  final bool Function(String) allowed;
  Set<String>? _permitted;
  bool get hasListeners => _permitted?.isNotEmpty ?? false;
  final lk.Room voice;
  final lk.Room room;
  lk.EventsListener<lk.RoomEvent>? listener;

  void sync({bool force = false}) {
    final next = {
      for (final peer in voice.remoteParticipants.values)
        if (supportsSeparateSound(peer.metadata) && allowed(peer.identity))
          peer.identity,
    };
    if (!force && setEquals(next, _permitted)) return;
    room.localParticipant?.setTrackSubscriptionPermissions(
      allParticipantsAllowed: false,
      trackPermissions: [
        for (final identity in next)
          lk.ParticipantTrackPermission(identity, true, null),
      ],
    );
    _permitted = next;
  }

  void attach(void Function() onEnded) {
    final owner = voice.localParticipant, participant = room.localParticipant;
    if (owner == null ||
        participant == null ||
        !ownsSeparateSound(
          owner.identity,
          participant.identity,
          participant.metadata,
        )) {
      throw StateError('Unverified display sound participant');
    }
    listener = room.createListener()
      ..on<lk.RoomDisconnectedEvent>((_) => onEnded())
      ..on<lk.RoomReconnectingEvent>((_) => onEnded())
      ..on<lk.RoomReconnectedEvent>((_) => sync(force: true));
    sync();
  }

  Future<void> close() async {
    await listener?.dispose();
    listener = null;
    try {
      await room.disconnect().timeout(const Duration(seconds: 2));
    } catch (e) {
      Diagnostics.issue('mediaRelease', e);
    } finally {
      await room.dispose();
    }
  }
}
