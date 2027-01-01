import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'diagnostics.dart';
import 'models.dart';

lk.AudioPublishOptions microphonePublishOptions(VoiceQuality quality) =>
    lk.AudioPublishOptions(
      encoding: lk.AudioEncoding(maxBitrate: quality.bitsPerSecond),
      dtx: true,
      // Sending a full duplicate of the previous frame roughly doubles the
      // selected Opus budget. Leave normal Opus packet-loss handling enabled.
      red: false,
    );

// flutter_webrtc 1.8.0 Windows merges the supplied fields into native
// GetParameters(). The normal Dart encoding map would also write defaults
// for active and video fields, and a cached SSRC may predate negotiation.
class _WindowsBitratePatch extends rtc.RTCRtpParameters {
  _WindowsBitratePatch(this.bitrate);

  final int bitrate;

  @override
  Map<String, dynamic> toMap() => {
    'encodings': [
      {'maxBitrate': bitrate},
    ],
  };
}

/// 一个房间内串行切换麦克风。静音和退出立即阻止旧请求再次打开声音。
class LiveKitMicrophone {
  LiveKitMicrophone(
    this.participant, {
    bool? windows,
    this.canEnable,
    rtc.RTCPeerConnection? Function()? publisher,
    VoiceQuality quality = VoiceQuality.standard,
  }) : _windows = windows ?? Platform.isWindows,
       _publisher =
           publisher ??
           // ignore: invalid_use_of_internal_member
           (() => participant.room.engine.publisher?.pc),
       _quality = quality;

  final lk.LocalParticipant participant;
  final bool Function()? canEnable;
  final bool _windows;
  final rtc.RTCPeerConnection? Function() _publisher;
  VoiceQuality _quality;
  bool _qualityUnconfirmed = false;
  Future<void> _tail = Future<void>.value();
  int _revision = 0;
  bool _closed = false;
  bool _requested = false;
  bool _applying = false;
  lk.LocalAudioTrack? _detached;

  bool get _allowed => !_closed && _requested && (canEnable?.call() ?? true);

  // Require the same currently enabled track even after a pending device
  // refresh. A stall needs a fresh RTP sender, not only another capture input.
  bool prepareRepublish(lk.LocalAudioTrack expected) {
    if (_applying ||
        !_allowed ||
        !identical(expected, _track) ||
        expected.muted ||
        !expected.isActive ||
        !expected.mediaStreamTrack.enabled) {
      return false;
    }
    _detached = expected;
    return true;
  }

  // Silence is normal with DTX. Check the publication and native sender,
  // never a quiet speaker, a low bitrate or an unavailable statistics sample.
  Future<bool?> needsRecovery() async {
    if (_applying || !_allowed) return null;
    final revision = _revision;
    final track = _track;
    _detached = null;
    if (track == null) return true;
    // A remote mute can arrive before the permission-change event.
    if (track.muted) return null;
    final sender = track.sender;
    if (!track.isActive || sender == null) {
      _detached = track;
      return true;
    }
    if (!_windows) return !track.mediaStreamTrack.enabled;
    final pc = _publisher();
    if (pc == null) return null;
    final senders = await pc.getSenders();
    if (!_allowed ||
        revision != _revision ||
        _applying ||
        !identical(pc, _publisher()) ||
        !identical(track, _track) ||
        !identical(sender, track.sender) ||
        track.muted) {
      return null;
    }
    final actual = senders
        .where((s) => s.senderId == sender.senderId)
        .firstOrNull;
    if (actual == null || actual.track?.id != track.mediaStreamTrack.id) {
      _detached = track;
      return true;
    }
    return !track.mediaStreamTrack.enabled || actual.track?.enabled == false;
  }

  lk.LocalAudioTrack? get _track {
    final publication = participant.getTrackPublicationBySource(
      lk.TrackSource.microphone,
    );
    final track = publication?.track;
    return track is lk.LocalAudioTrack ? track : null;
  }

  void close() {
    _closed = true;
    ++_revision;
    _track?.mediaStreamTrack.enabled = false;
  }

  /// Update the existing sender without opening the mic or renegotiating.
  /// A future first publication and LiveKit's republish both use this choice.
  Future<void> setVoiceQuality(VoiceQuality quality) {
    final result = _tail.then((_) async {
      if (_closed || (quality == _quality && !_qualityUnconfirmed)) return;
      final track = _track;
      if (track != null) {
        final sender = track.sender;
        if (sender == null) throw StateError('没有可用的语音发送通道');
        // A native write may succeed even when the readback fails. Permit
        // restoration of the old choice even if its value has not changed.
        _qualityUnconfirmed = true;
        await _setBitrate(track, sender, quality.bitsPerSecond);
        if (_closed ||
            !identical(track, _track) ||
            !identical(track.sender, sender)) {
          throw StateError('语音发送端已变化，请重试音质设置');
        }
        track.lastPublishOptions = microphonePublishOptions(quality);
      }
      _quality = quality;
      _qualityUnconfirmed = false;
    });
    _tail = result.catchError((Object _) {});
    return result;
  }

  Future<void> _setBitrate(
    lk.LocalAudioTrack track,
    rtc.RTCRtpSender sender,
    int bitrate,
  ) async {
    final pc = _publisher();
    if (pc == null) throw StateError('没有可用的语音连接');
    // setParameters stores its argument locally before the native write, even
    // on failure. Use disposable wrappers and read back from the native peer.
    Future<rtc.RTCRtpSender> readSender() async {
      final senders = await pc.getSenders();
      if (_closed ||
          !identical(pc, _publisher()) ||
          !identical(track, _track) ||
          !identical(sender, track.sender)) {
        throw StateError('语音发送端已变化，请重试音质设置');
      }
      return senders.singleWhere(
        (s) =>
            s.senderId == sender.senderId &&
            s.track?.id == track.mediaStreamTrack.id &&
            s.parameters.encodings?.length == 1,
        orElse: () => throw StateError('没有可用的语音发送通道'),
      );
    }

    final active = await readSender();
    if (_windows) {
      if (!await active.setParameters(_WindowsBitratePatch(bitrate))) {
        throw StateError('语音发送端没有接受新的码率');
      }
    } else {
      await _setMobileBitrate(active, bitrate);
    }
    final verified = await readSender();
    final actual = verified.parameters.encodings!.single.maxBitrate;
    Diagnostics.event('voice.quality', {
      'maxBitrate': ?actual,
      'red': false,
    }, level: actual == bitrate ? 'info' : 'warn');
    if (actual != bitrate) {
      throw StateError('语音发送端的码率没有更新');
    }
    sender.parameters.encodings = verified.parameters.encodings;
  }

  static Future<void> _setMobileBitrate(
    rtc.RTCRtpSender sender,
    int bitrate,
  ) async {
    final params = sender.parameters;
    final layers = params.encodings;
    if (layers == null || layers.length != 1) {
      throw StateError('没有可用的语音发送通道');
    }
    final layer = layers.single;
    final previous = layer.maxBitrate;
    layer.maxBitrate = bitrate;
    try {
      if (!await sender.setParameters(params)) {
        throw StateError('语音发送端没有接受新的码率');
      }
    } catch (_) {
      layer.maxBitrate = previous;
      rethrow;
    }
  }

  Future<void> apply(
    bool enabled,
    lk.AudioCaptureOptions options, {
    bool forceRestart = false,
  }) {
    if (_closed) return Future<void>.value();
    final revision = ++_revision;
    final releaseRecorder = !enabled && forceRestart && !_windows;
    _requested = enabled;
    _applying = true;
    // 不能等正在打开的设备返回后才静音。待替换的流在交接完成前也一直禁用。
    if (!enabled) _track?.mediaStreamTrack.enabled = false;
    final result = _tail.then((_) async {
      // A route change or a fast resume can queue another request before the
      // interruption reaches the head of this queue. It must not cancel the
      // recorder release: the next enable must reopen a fresh input.
      if (_closed || (revision != _revision && !releaseRecorder)) return;
      if (!enabled) {
        final pub = participant.getTrackPublicationBySource(lk.TrackSource.microphone);
        if (releaseRecorder && pub != null) {
          // A hard system interruption must relinquish the recorder even
          // when an already manually muted publication is still capturing.
          // Recreate only on a later policy-approved enable.
          final track = pub.track;
          _detached = null;
          try {
            await participant.removePublishedTrack(pub.sid);
          } finally {
            if (track != null && track.isActive) await track.stop();
          }
        } else {
          await _track?.mute(stopOnMute: false);
        }
        return;
      }
      if (!_allowed) return;
      var track = _track;
      if (forceRestart && track != null && identical(track, _detached)) {
        final pub = participant.getTrackPublicationBySource(
          lk.TrackSource.microphone,
        );
        if (!identical(pub?.track, track) || track.muted) return;
        track.mediaStreamTrack.enabled = false;
        await participant.removePublishedTrack(pub!.sid);
        if (revision != _revision || !_allowed || _track != null) return;
        track = null;
      }
      _detached = null;
      if (track == null) {
        final first = await lk.LocalAudioTrack.create(options);
        if (revision != _revision || !_allowed || _track != null) {
          await first.dispose();
          return;
        }
        // 发布协商期间松开按键或退出房间，不能在协商结束时发出声音。
        first.mediaStreamTrack.enabled = false;
        try {
          await participant.publishAudioTrack(
            first,
            publishOptions: microphonePublishOptions(_quality),
          );
        } catch (_) {
          await first.dispose();
          rethrow;
        }
        if (revision == _revision &&
            _allowed &&
            identical(_track, first) &&
            !first.muted) {
          first.mediaStreamTrack.enabled = true;
        }
        return;
      }

      final current = track.currentOptions;
      final changed =
          current.echoCancellation != options.echoCancellation ||
          current.noiseSuppression != options.noiseSuppression ||
          current.autoGainControl != options.autoGainControl;
      if (_windows) {
        if (changed || forceRestart || current.deviceId != options.deviceId) {
          await _replaceWindowsInput(track, options, revision);
        }
      } else if (changed) {
        // LiveKit 2.16.0 的安卓和 iOS 原生热更新接口。Windows 未实现。
        // ignore: experimental_member_use
        await track.setAudioProcessingOptions(options.processing);
      }
      if (revision != _revision || !_allowed || !identical(_track, track)) {
        return;
      }
      if (track.muted) {
        await track.unmute(stopOnMute: false);
      } else if (!track.mediaStreamTrack.enabled) {
        track.mediaStreamTrack.enabled = true;
      }
    });
    // 错误由本次调用者处理，不让它挡住随后的静音或重试。
    final settled = result.whenComplete(() {
      if (revision == _revision) _applying = false;
    });
    _tail = settled.catchError((Object _) {});
    return settled;
  }

  Future<void> _replaceWindowsInput(
    lk.LocalAudioTrack track,
    lk.AudioCaptureOptions options,
    int revision,
  ) async {
    final sender = track.sender;
    if (sender == null || track.processor != null) {
      throw StateError('当前麦克风暂时无法切换，请稍后重试');
    }
    // LiveKit 2.16.0 已有发布时 setMicrophoneEnabled 只切静音。restartTrack
    // 又会先销毁旧流并吞掉 replaceTrack 的错误，因此在原发送端做两阶段交接。
    final previous = track.mediaStream;
    final previousInput = track.mediaStreamTrack;
    final stream = await rtc.navigator.mediaDevices.getUserMedia({
      'audio': options.toMediaConstraintsMap(),
      'video': false,
    });
    var adopted = false;
    try {
      final input = stream.getAudioTracks().single;
      input.enabled = false;
      final actual = input.getSettings();
      if (actual['echoCancellation'] != options.echoCancellation ||
          actual['noiseSuppression'] != options.noiseSuppression ||
          actual['autoGainControl'] != options.autoGainControl) {
        throw StateError('麦克风没有采用新的语音设置');
      }
      if (revision != _revision || !identical(_track, track)) return;
      await sender.replaceTrack(input);
      if (_closed || !identical(_track, track)) return;
      if (!identical(track.sender, sender) || sender.track?.id != input.id) {
        throw StateError('当前发送端已变化，请重试麦克风设置');
      }
      // 如果此时用户已静音，依旧交接禁用的流，由排队的新请求决定是否开麦。
      input.onEnded = previousInput.onEnded;
      previousInput.onEnded = null;
      // LiveKit 2.16.0 的流交接入口。与 restartTrack 保持相同的发布对象和监听器。
      // ignore: invalid_use_of_internal_member
      track.updateMediaStreamAndTrack(stream, input);
      track.currentOptions = options;
      adopted = true;
      unawaited(_release(previous));
    } finally {
      if (!adopted) await _release(stream);
    }
  }

  static Future<void> _release(rtc.MediaStream stream) async {
    for (final input in stream.getAudioTracks()) {
      try {
        await input.stop();
      } catch (_) {}
    }
    try {
      await stream.dispose();
    } catch (_) {}
  }
}
