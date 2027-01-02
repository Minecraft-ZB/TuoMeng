import 'dart:async';

import 'package:flutter/services.dart';

/// The Android bridge requests fresh MediaProjection approval, starts a
/// separate display foreground service, and hands one grant to getDisplayMedia.
/// Nothing in this path requests a microphone or changes audio focus.
abstract final class AndroidScreenShare {
  static const _channel = MethodChannel('tuomeng/android_screen_share');
  static final _stopped = StreamController<void>.broadcast();
  static int _next = 0;
  static int? _current;

  static Stream<void> get stopped => _stopped.stream;

  static Future<bool> start({
    required int width,
    required int height,
    required int fps,
  }) async {
    if (_current != null) return false;
    final id = ++_next;
    _current = id;
    _channel.setMethodCallHandler((call) async {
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
