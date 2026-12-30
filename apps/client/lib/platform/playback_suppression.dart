import 'dart:async';

import 'package:flutter/services.dart';

/// The platform channel is FIFO. Never wait for a pending start or status
/// request before sending stop, and never let an older reply update the UI.
class WindowsPlaybackSuppression {
  WindowsPlaybackSuppression(this.onChanged);

  static const _channel = MethodChannel('tuomeng/windows_audio');
  final void Function() onChanged;
  Timer? _poll;
  bool _requested = false;
  String? _output;
  int _revision = 0;
  String _status = 'off';
  String get status => _status;

  void request(bool enabled, {String? outputDeviceId}) {
    final output = enabled ? outputDeviceId : null;
    if (_requested == enabled && _output == output) return;
    _requested = enabled;
    _output = output;
    final revision = ++_revision;
    _poll?.cancel();
    _status = enabled ? 'starting' : 'off';
    unawaited(_apply(enabled, output, revision));
    scheduleMicrotask(onChanged);
  }

  Future<void> _apply(bool enabled, String? output, int revision) async {
    bool accepted = false;
    try {
      accepted =
          await _channel
              .invokeMethod<bool>('setPlaybackSuppression', {
                'enabled': enabled,
                'outputDeviceId': output,
              })
              .timeout(const Duration(seconds: 3)) ==
          true;
    } catch (_) {
      // Older runners may have no native support. Keep the call usable.
    }
    if (revision != _revision || !enabled) return;
    if (!accepted) {
      _status = 'unavailable';
      onChanged();
      return;
    }
    await _readStatus(revision);
  }

  Future<void> _readStatus(int revision) async {
    if (revision != _revision || !_requested) return;
    String? state;
    try {
      state = await _channel
          .invokeMethod<String>('playbackSuppressionStatus')
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    if (revision != _revision || !_requested) return;
    final next = state == 'ready' || state == 'starting'
        ? state!
        : 'unavailable';
    if (next != _status) {
      _status = next;
      onChanged();
    }
    if (revision == _revision && _requested) {
      _poll = Timer(const Duration(seconds: 1), () => _readStatus(revision));
    }
  }
}
