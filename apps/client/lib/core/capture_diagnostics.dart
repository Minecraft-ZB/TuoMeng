import 'dart:async';

import 'package:flutter/services.dart';

import 'diagnostics.dart';

typedef CaptureSample = Map<String, int>;

Future<CaptureSample?> readCaptureSample() async {
  try {
    return await const MethodChannel('tuomeng/windows_audio')
        .invokeMapMethod<String, int>('captureDiagnostics')
        .timeout(const Duration(milliseconds: 600));
  } on Exception {
    return null; // Older or compatibility hosts may not expose the counters.
  }
}

/// Keep one pre-change sample in memory. Around a join/leave record both sides
/// of the transition. During stable calls send sparse checkpoints and repairs.
/// All readings come from an already active microphone; never start a track.
class CaptureDiagnostics {
  CaptureDiagnostics({
    this.read = readCaptureSample,
    this.emit = Diagnostics.event,
  });

  final Future<CaptureSample?> Function() read;
  final void Function(String kind, Map<String, Object?> data, {String level})
  emit;
  Timer? _timer;
  int _epoch = 0;
  int? _members;
  CaptureSample? _previous;
  int _sample = 0;
  int _misses = 0;
  final _age = Stopwatch();

  void observe(int? members) {
    if (_members == members) return;
    final previous = _previous;
    final oldCount = _members;
    _members = members;
    _timer?.cancel();
    final epoch = ++_epoch;
    _sample = 0;
    _misses = 0;
    if (members == null) {
      _previous = null;
      return;
    }
    if (previous != null &&
        oldCount != null &&
        _age.elapsedMilliseconds < 2200) {
      _log(previous, oldCount, 'before', age: _age.elapsedMilliseconds);
    }
    unawaited(_tick(epoch, members));
    _timer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_tick(epoch, members)),
    );
  }

  Future<void> _tick(int epoch, int members) async {
    final data = await read();
    if (epoch != _epoch) return;
    if (data == null || data['active'] != 1 || data['muted'] != 0) {
      // Never treat silence or a missing method as evidence of a failed mic.
      if (++_misses == 3 && data != null && data['active'] == 0) {
        emit('audio.issue', {
          'reason': 'capture',
          'phase': 'missing',
          'count': members,
        }, level: 'warn');
      }
      return;
    }
    _misses = 0;
    final old = _previous;
    final changed = old == null || old['session'] != data['session'];
    final recovered =
        (data['recoveries'] ?? 0) > (changed ? 0 : old['recoveries'] ?? 0);
    if (changed ||
        recovered ||
        const {0, 1, 3, 7}.contains(_sample) ||
        _sample % 30 == 0) {
      _log(
        data,
        members,
        recovered
            ? 'recovery'
            : changed
            ? 'start'
            : _sample <= 7
            ? 'after'
            : 'periodic',
      );
    }
    _sample++;
    _previous = data;
    _age
      ..reset()
      ..start();
  }

  void _log(CaptureSample d, int count, String point, {int age = 0}) {
    final flags = d['flags'];
    emit(
      point == 'recovery' ? 'audio.issue' : 'audio.state',
      {
        'point': point,
        'count': count,
        'category': 'microphone',
        if (point == 'recovery') ...{'phase': 'restored', 'reason': 'capture'},
        'captureSession': ?d['session'],
        'captureFrames': ?d['validFrames'],
        'sampleMs': (d['ageMs'] ?? 0) + age,
        if ((d['delayMs'] ?? -1) >= 0) 'echoDelayMs': d['delayMs'],
        if (flags != null) ...{
          'echoCancellation': flags & 1 != 0,
          'noiseSuppression': flags & 2 != 0,
          'autoGain': flags & 4 != 0,
        },
        'enhancedNoise': d['enhancedNoise'] == 1,
        'legacyEcho': d['legacyEcho'] == 1,
        for (final k in const [
          'inputDbfs',
          'referenceDbfs',
          'apmDbfs',
          'filteredDbfs',
          'outputDbfs',
          'referenceFrames',
          'matchedFrames',
          'voicedFrames',
          'mutedFrames',
          'discontinuities',
          'reopens',
          'recoveries',
          'recoveryReason',
          'gainPercent',
        ])
          if (d.containsKey(k)) k: d[k],
      },
      level: point == 'recovery' ? 'warn' : 'info',
    );
  }

  void dispose() => observe(null);
}
