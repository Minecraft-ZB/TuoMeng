import 'dart:async';
import 'dart:io';

import 'package:livekit_client/livekit_client.dart' as lk;

import '../platform/android_screen_share.dart';
import 'diagnostics.dart';
import 'screen_share_policy.dart';
import 'screen_share_sound.dart';
import 'share_permission.dart';

/// Owns exactly one consent, its local tracks and their publication SIDs.
/// In particular a cancelled Android prompt must not publish in the next room.
class DesktopCapture {
  DesktopCapture(this.room, this.settings, this.onEnded);
  final lk.Room room;
  final ShareSettings settings;
  final void Function() onEnded;
  final _tracks = <lk.LocalTrack>[];
  StreamSubscription<void>? _systemStop;
  lk.LocalVideoTrack? video;
  lk.LocalAudioTrack? audio;
  String? sid;
  (int, int)? source;
  String? _windowId;
  DisplayRoomFactory? audioRoomFactory;
  DisplaySoundRoom? playback;
  bool Function(String)? mayHearPlayback;
  bool _audioFailed = false;
  Future<void>? _releasingAudio;
  StreamSubscription<String>? _audioListener;
  void Function(String)? onAudioStatus;
  bool _closed = false;
  bool _projection = false;

  Future<bool> open(
    String? id, {
    required bool window,
    required void Function() beforePublish,
  }) async {
    if (Platform.isAndroid) {
      _systemStop = AndroidScreenShare.stopped.listen((_) => onEnded());
      if (settings.audio) {
        _audioListener = AndroidScreenShare.audioStatus.listen((s) {
          if (s == 'failed') {
            _failPlayback();
          } else if (!_closed && !_audioFailed && audio != null) {
            onAudioStatus?.call(s);
          }
        });
      }
      _projection = await AndroidScreenShare.start(
        audio: settings.audio,
        width: settings.width,
        height: settings.height,
        fps: settings.fps,
      );
      if (!_projection || _closed) return false;
    } else {
      if (id == null || id.isEmpty) return false;
      source = await prepareDesktopSource(id, window: window);
      _windowId = window ? id : null;
      if (_closed) return false;
    }
    final options = settings.capture(id);
    final tracks = settings.audio
        ? Platform.isAndroid
              ? await createPlaybackTracks(options)
              : await lk.LocalVideoTrack.createScreenShareTracksWithAudio(
                  options,
                )
        : [await lk.LocalVideoTrack.createScreenShareTrack(options)];
    _tracks.addAll(tracks);
    if (_closed) return false;
    final local = room.localParticipant;
    if (local == null || room.connectionState != lk.ConnectionState.connected) {
      return false;
    }
    final picture = tracks.whereType<lk.LocalVideoTrack>().single;
    video = picture;
    audio = tracks.whereType<lk.LocalAudioTrack>().firstOrNull;
    // Do not send a first frame or application sound until sender caps are
    // applied and a viewer has explicitly requested this specific screen.
    for (final track in _tracks) {
      track.mediaStreamTrack.enabled = false;
    }
    if (Platform.isAndroid &&
        settings.audio &&
        (audio == null || _audioFailed)) {
      _failPlayback();
    }
    beforePublish();
    final pub = await local.publishVideoTrack(
      picture,
      publishOptions: settings.publish,
    );
    sid = pub.sid;
    if (_closed) return false;
    // With RID simulcast the SFU learns the video SSRCs from initial RTP,
    // unlike single-layer SDP. Keep capture disabled (black only) until its
    // first keyframe has identified the layers, before disabling encoders.
    if (settings.layerCount > 1) {
      await Future<void>.delayed(const Duration(milliseconds: 650));
      if (_closed) return false;
    }
    if (audio case final sound?) {
      try {
        var target = local;
        if (Platform.isAndroid) {
          final factory = audioRoomFactory;
          final id = sound.mediaStreamTrack.id;
          if (factory == null || id == null || id.isEmpty) {
            throw StateError('Missing isolated audio room');
          }
          final aux = DisplaySoundRoom(
            room,
            await factory(id),
            mayHearPlayback ?? (_) => false,
          );
          if (_closed || _audioFailed || sound != audio) {
            await aux.close();
            return !_closed;
          }
          playback = aux;
          aux.attach(_failPlayback);
          target = aux.room.localParticipant!;
        }
        await target.publishAudioTrack(
          sound,
          publishOptions: const lk.AudioPublishOptions(
            name: 'screen_audio',
            encoding: lk.AudioEncoding(maxBitrate: 96000),
            dtx: false,
            red: false,
          ),
        );
      } catch (e) {
        if (!Platform.isAndroid) rethrow;
        Diagnostics.issue('displayAudio', e);
        _failPlayback();
      }
    }
    return !_closed;
  }

  void _failPlayback() {
    if (_closed) return;
    _audioFailed = true;
    final sound = audio;
    final aux = playback;
    final listener = _audioListener;
    audio = null;
    playback = null;
    _audioListener = null;
    sound?.mediaStreamTrack.enabled = false;
    onAudioStatus?.call('failed');
    if (sound == null && listener == null && aux == null) return;
    _releasingAudio = _releasePlayback(sound, aux, listener);
  }

  Future<void> _releasePlayback(
    lk.LocalAudioTrack? sound,
    DisplaySoundRoom? aux,
    StreamSubscription<String>? listener,
  ) async {
    try {
      await listener?.cancel();
      if (sound != null && !sound.isDisposed) {
        await sound.mediaStreamTrack.stop();
      }
    } catch (e) {
      Diagnostics.issue('mediaRelease', e);
    }
    try {
      await aux?.close();
    } catch (e) {
      Diagnostics.issue('mediaRelease', e);
    }
    if (sound != null && !sound.isDisposed) {
      try {
        await sound.dispose();
      } catch (e) {
        Diagnostics.issue('mediaRelease', e);
      }
    }
  }

  ShareEncoding? _requested, _applied;
  bool _writing = false;
  bool _audioWasActive = false;
  bool get _mayPlay => playback?.hasListeners ?? true;
  int _failures = 0;
  Future<void> checkWindow() async {
    final window = _windowId;
    if (!Platform.isWindows || window == null || _closed) return;
    try {
      final size = await prepareDesktopSource(window, window: true);
      if (!_closed && size != null) source = size;
    } catch (_) {
      if (!_closed) onEnded();
    }
  }

  /// One serialized producer per share. Never patch microphone senders.
  Future<void> update(ShareEncoding plan, {bool force = false}) async {
    if (_closed || sid == null) return;
    if (force) _applied = null;
    _requested = plan;
    if (_writing) return;
    _writing = true;
    try {
      while (!_closed &&
          (_requested != _applied ||
              _audioWasActive != (_requested!.active && _mayPlay))) {
        final desired = _requested!;
        final sendSound = desired.active && _mayPlay;
        if (!desired.active) _gate(false);
        if (!sendSound) audio?.mediaStreamTrack.enabled = false;
        // Read native senders each time. Applying a partial patch to a
        // disposable wrapper leaves LiveKit's own cached parameters intact.
        // ignore: invalid_use_of_internal_member
        final pc = room.engine.publisher?.pc;
        if (pc == null) throw StateError('No publisher');
        final senders = await pc.getSenders();
        if (_closed) return;
        for (final track in _tracks) {
          if (_closed) return;
          if (track is lk.LocalAudioTrack && track != audio) continue;
          final roomForAudio = playback?.room;
          // ignore: invalid_use_of_internal_member
          final soundPc = roomForAudio?.engine.publisher?.pc;
          final pool = track == audio && roomForAudio != null
              ? await soundPc!.getSenders()
              : senders;
          final sender = pool.firstWhere(
            (s) =>
                s.senderId == track.sender?.senderId &&
                s.track?.id == track.mediaStreamTrack.id,
          );
          final count = sender.parameters.encodings?.length ?? 0;
          final patch = ShareSenderPatch(
            desired,
            sound: track == audio,
            soundEnabled: sendSound,
            layers: track == audio ? 1 : count.clamp(1, 3),
          );
          if (!await sender.setParameters(patch)) {
            throw StateError('Sender limits rejected');
          }
        }
        if (_closed) return;
        _applied = desired;
        _audioWasActive = sendSound;
        _failures = 0;
        if (desired.active && _requested == desired) _gate(true);
      }
    } catch (e) {
      if (_closed) return;
      _gate(false);
      _applied = null;
      Diagnostics.event('share.state', {
        'phase': 'failed',
        'code': Diagnostics.code(e),
      }, level: 'warn');
      // A negotiation can transiently reject setParameters. Retry on the next
      // stats tick; never fall back to a full-resolution, uncapped stream.
      if (++_failures >= 4) onEnded();
    } finally {
      _writing = false;
    }
  }

  void _gate(bool enabled) {
    for (final track in _tracks) {
      if (track is lk.LocalAudioTrack && track != audio) continue;
      final allow = enabled && (track != audio || _mayPlay);
      if (track.mediaStreamTrack.enabled != allow) {
        track.mediaStreamTrack.enabled = allow;
      }
    }
  }

  /// Safe to call again if another async operation returned after cancellation.
  Future<void> close() async {
    _closed = true;
    _gate(false);
    final listener = _systemStop;
    _systemStop = null;
    if (listener != null) await listener.cancel();
    await _audioListener?.cancel();
    _audioListener = null;
    // Release MediaProjection even if the server is unreachable and
    // unpublishing has to wait for a network timeout.
    if (_projection || listener != null) {
      _projection = false;
      try {
        await AndroidScreenShare.stop();
      } catch (e) {
        Diagnostics.issue('mediaRelease', e);
      }
    }
    await _releasingAudio;
    final aux = playback;
    playback = null;
    if (aux != null) {
      try {
        await aux.close();
      } catch (e) {
        Diagnostics.issue('mediaRelease', e);
      }
    }
    final local = room.localParticipant;
    final owned = _tracks.toList();
    final pubs = local?.trackPublications.values
        .where((p) => owned.contains(p.track))
        .toList();
    if (local != null && pubs != null) {
      await Future.wait(
        pubs.map((pub) async {
          try {
            await local.removePublishedTrack(pub.sid);
          } catch (e) {
            Diagnostics.issue('mediaRelease', e);
          }
        }),
      );
    }
    for (final track in owned) {
      if (!track.isDisposed) {
        try {
          await track.dispose();
        } catch (e) {
          Diagnostics.issue('mediaRelease', e);
        }
      }
    }
  }
}
