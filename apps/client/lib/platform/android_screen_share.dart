import 'dart:async';

import 'package:flutter/services.dart';

/// The Android bridge requests fresh MediaProjection approval, starts a
/// separate display foreground service, and hands one grant to getDisplayMedia.
/// Only an explicit playback request may ask for Android's RECORD_AUDIO
/// permission. Playback never opens a microphone or changes audio focus.
abstract final class AndroidScreenShare {
  static const _channel = MethodChannel('tuomeng/android_screen_share');
  static final _stopped = StreamController<void>.broadcast();
  static final _audioStatus = StreamController<String>.broadcast();
  static int _next = 0;
  static int? _current;

  static Stream<void> get stopped => _stopped.stream;
  static Stream<String> get audioStatus => _audioStatus.stream;

  static Future<bool> get supportsAudio async {
    try {
      return await _channel.invokeMethod<bool>('supportsAudio') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> start({
    required int width,
    required int height,
    required int fps,
    bool audio = false,
  }) async {
    if (_current != null) return false;
    final id = ++_next;
    _current = id;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'audioStatus' && _current != null) {
        final args = call.arguments;
        if (args is Map && args['id'] == _current) {
          final status = args['status'];
          if (status == 'live' || status == 'silent' || status == 'failed') {
            _audioStatus.add(status as String);
          }
        }
      }
      if (call.method == 'stopped' && call.arguments == _current) {
        _current = null;
        _stopped.add(null);
      }
    });
    try {
      final ready = await _channel.invokeMethod<bool>('start', {
        'id': id,
        'width': width,
        'height': height,
        'fps': fps,
        'audio': audio,
      });
      if (_current != id) return false;
      if (ready == true) return true;
      _current = null;
      return false;
    } on Exception {
      if (_current == id) await stop();
      rethrow;
    }
  }

  static Future<void> stop() async {
    final id = _current;
    if (id == null) return;
    _current = null;
    await _channel.invokeMethod<void>('stop', {'id': id});
  }
}
