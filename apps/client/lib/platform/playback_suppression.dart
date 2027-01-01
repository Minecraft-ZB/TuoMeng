import '../core/diagnostics.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';

enum PlaybackState {
  off,
  starting,
  unavailable,
  headphones,
  waiting,
  learning,
  matched,
  doubleTalk,
}

/// Only status and transient measurements cross the channel. A running worker or a
/// successful request alone is never evidence of an acoustic match.
typedef PlaybackReport = ({
  PlaybackState state,
  PlaybackMode? mode,
  int? delayMs,
  int? reductionDb,
});

PlaybackReport _empty(PlaybackState state) =>
    (state: state, mode: null, delayMs: null, reductionDb: null);

PlaybackReport _decode(Map<Object?, Object?>? data) {
  if (data == null) return _empty(PlaybackState.unavailable);
  final state = PlaybackState.values.firstWhere(
    (s) => s.name == data['state'],
    orElse: () => PlaybackState.unavailable,
  );
  final mode = PlaybackMode.values
      .where((m) => m != PlaybackMode.auto && m.name == data['mode'])
      .firstOrNull;
  if (state == PlaybackState.off || state == PlaybackState.unavailable) {
    return _empty(PlaybackState.unavailable);
  }
  if (state == PlaybackState.starting) return _empty(state);
  if (mode == null ||
      (state == PlaybackState.headphones) !=
          (mode == PlaybackMode.headphones)) {
    return _empty(PlaybackState.unavailable);
  }
  final matched =
      state == PlaybackState.matched || state == PlaybackState.doubleTalk;
  int? measure(String key) {
    final n = data[key];
    return matched && n is int && n >= 0 ? n : null;
  }

  return (
    state: state,
    mode: mode,
    delayMs: measure('delayMs'),
    reductionDb: measure('reductionDb'),
  );
}

/// Keep changing readings local to the settings panel. A new request supersedes
/// pending start and poll replies immediately, including on mute and leave.
class WindowsPlaybackSuppression extends ValueNotifier<PlaybackReport> {
  WindowsPlaybackSuppression() : super(_empty(PlaybackState.off));

  static const _channel = MethodChannel('tuomeng/windows_audio');
  Timer? _poll;
  ({String output, PlaybackMode mode})? _target;
  int _revision = 0;
  bool _disposed = false;

  @override
  void addListener(VoidCallback listener) {
    final refresh = !hasListeners && (_poll?.isActive ?? false);
    super.addListener(listener);
    if (refresh) {
      _poll?.cancel();
      final revision = _revision;
      _poll = Timer(Duration.zero, () => _readStatus(revision));
    }
  }

  void request(
    bool enabled, {
    String? outputDeviceId,
    PlaybackMode mode = PlaybackMode.auto,
  }) {
    if (_disposed) return;
    final target =
        enabled && outputDeviceId != null && outputDeviceId.isNotEmpty
        ? (output: outputDeviceId, mode: mode)
        : null;
    final idle = enabled ? PlaybackState.unavailable : PlaybackState.off;
    if (_target == target) {
      if (target == null) value = _empty(idle);
      return;
    }
    _target = target;
    final revision = ++_revision;
    _poll?.cancel();
    // FIFO: do not wait for an earlier start or a diagnostic response to stop.
    unawaited(_apply(target?.output, mode, revision));
    value = _empty(target == null ? idle : PlaybackState.starting);
  }

  Future<void> _apply(String? output, PlaybackMode mode, int revision) async {
    bool accepted = false;
    try {
      accepted =
          await _channel
              .invokeMethod<bool>('setPlaybackSuppression', {
                'enabled': output != null,
                'outputDeviceId': output,
                'mode': mode.name,
              })
              .timeout(const Duration(seconds: 3)) ==
          true;
    } catch (_) {
      // A missing channel must not interrupt speech.
    }
    if (revision != _revision || output == null) return;
    if (!accepted) {
      value = _empty(PlaybackState.unavailable);
      return;
    }
    await _readStatus(revision);
  }

  Future<void> _readStatus(int revision) async {
    Map<Object?, Object?>? raw;
    try {
      raw = await _channel
          .invokeMapMethod<Object?, Object?>('playbackSuppressionInfo')
          .timeout(const Duration(seconds: 2));
    } catch (error) { Diagnostics.issue('deviceStop',error); }
    if (revision != _revision) return;
    value = _decode(raw);
    if (revision == _revision && _target != null) {
      _poll = Timer(
        // The native overlap indicator is held for 320 ms. Read often
        // enough to see short interjections while the panel is visible.
        Duration(milliseconds: hasListeners ? 250 : 1500),
        () => _readStatus(revision),
      );
    }
  }

  @override
  void dispose() {
    request(false);
    _disposed = true;
    ++_revision;
    _poll?.cancel();
    super.dispose();
  }
}
