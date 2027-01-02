import 'dart:async';
import 'dart:io';

import 'package:livekit_client/livekit_client.dart' as lk;

import '../platform/android_screen_share.dart';
import 'diagnostics.dart';
import 'screen_share_policy.dart';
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
  bool _closed = false;
  bool _projection = false;

  Future<bool> open(
    String? id, {
    required bool window,
    required void Function() beforePublish,
  }) async {
    if (Platform.isAndroid) {
      _systemStop = AndroidScreenShare.stopped.listen((_) => onEnded());
      _projection = await AndroidScreenShare.start(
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
        ? await lk.LocalVideoTrack.createScreenShareTracksWithAudio(options)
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
    beforePublish();
    final pub = await local.publishVideoTrack(
      picture,
      publishOptions: settings.publish,
    );
    sid = pub.sid;
    if (_closed) return false;
    if (audio case final sound?) {
      await local.publishAudioTrack(
        sound,
        publishOptions: const lk.AudioPublishOptions(
          name: 'screen_audio',
          encoding: lk.AudioEncoding(maxBitrate: 96000),
          dtx: false,
          red: false,
        ),
      );
    }
    return !_closed;
  }

  ShareEncoding? _requested, _applied;
  bool _writing = false;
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
      while (!_closed && _requested != _applied) {
        final desired = _requested!;
        if (!desired.active) _gate(false);
        // Read native senders each time. Applying a partial patch to a
        // disposable wrapper leaves LiveKit's own cached parameters intact.
        // ignore: invalid_use_of_internal_member
        final pc = room.engine.publisher?.pc;
        if (pc == null) throw StateError('No publisher');
        final senders = await pc.getSenders();
        if (_closed) return;
        for (final track in _tracks) {
          if (_closed) return;
          final sender = senders.firstWhere(
            (s) =>
                s.senderId == track.sender?.senderId &&
                s.track?.id == track.mediaStreamTrack.id,
          );
          final patch = ShareSenderPatch(desired, sound: track == audio);
          if (!await sender.setParameters(patch)) {
            throw StateError('Sender limits rejected');
          }
        }
        if (_closed) return;
        _applied = desired;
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
      if (track.mediaStreamTrack.enabled != enabled) {
        track.mediaStreamTrack.enabled = enabled;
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
