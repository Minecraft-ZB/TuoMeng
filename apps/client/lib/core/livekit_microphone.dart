import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'models.dart';

lk.AudioPublishOptions microphonePublishOptions(VoiceQuality quality) =>
    lk.AudioPublishOptions(
      encoding: lk.AudioEncoding(maxBitrate: quality.bitsPerSecond),
      dtx: true,
      red: true,
    );

/// 一个房间内串行切换麦克风。静音和退出立即阻止旧请求再次打开声音。
class LiveKitMicrophone {
  LiveKitMicrophone(
    this.participant, {
    bool? windows,
    VoiceQuality quality = VoiceQuality.standard,
  }) : _windows = windows ?? Platform.isWindows,
       _quality = quality;

  final lk.LocalParticipant participant;
  final bool _windows;
  VoiceQuality _quality;
  Future<void> _tail = Future<void>.value();
  int _revision = 0;
  bool _closed = false;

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
      if (_closed || quality == _quality) return;
      final track = _track;
      if (track != null) {
        final sender = track.sender;
        final params = sender?.parameters;
        final layers = params?.encodings;
        if (sender == null ||
            params == null ||
            layers == null ||
            layers.length != 1) {
          throw StateError('没有可用的语音发送通道');
        }
        final layer = layers.single;
        final previous = layer.maxBitrate;
        layer.maxBitrate = quality.bitsPerSecond;
        try {
          if (!await sender.setParameters(params)) {
            throw StateError('语音发送端没有接受新的码率');
          }
        } catch (_) {
          // flutter_webrtc caches the supplied parameters even on failure.
          layer.maxBitrate = previous;
          rethrow;
        }
        if (_closed || !identical(track, _track)) return;
        track.lastPublishOptions = microphonePublishOptions(quality);
      }
      _quality = quality;
    });
    _tail = result.catchError((Object _) {});
    return result;
  }

  Future<void> apply(
    bool enabled,
    lk.AudioCaptureOptions options, {
    bool forceRestart = false,
  }) {
    if (_closed) return Future<void>.value();
    final revision = ++_revision;
    // 不能等正在打开的设备返回后才静音。待替换的流在交接完成前也一直禁用。
    if (!enabled) _track?.mediaStreamTrack.enabled = false;
    final result = _tail.then((_) async {
      if (revision != _revision) return;
      if (!enabled) {
        await _track?.mute(stopOnMute: false);
        return;
      }
      final track = _track;
      if (track == null) {
        final first = await lk.LocalAudioTrack.create(options);
        if (revision != _revision) {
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
        if (revision == _revision && identical(_track, first)) {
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
      if (revision != _revision || !identical(_track, track)) return;
      if (track.muted) {
        await track.unmute(stopOnMute: false);
      } else if (!track.mediaStreamTrack.enabled) {
        track.mediaStreamTrack.enabled = true;
      }
    });
    // 错误由本次调用者处理，不让它挡住随后的静音或重试。
    _tail = result.catchError((Object _) {});
    return result;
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
