import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

/// A sender report can include other tracks. Only accept the local mic's
/// normalized audio level, never a remote or a previous input's reading.
double? microphoneLevel(List<rtc.StatsReport> reports, String? trackId) {
  if (trackId == null || trackId.isEmpty) return null;
  for (final report in reports) {
    final values = report.values;
    if (report.type != 'media-source' ||
        values['kind'] != 'audio' ||
        values['trackIdentifier'] != trackId ||
        values['remoteSource'] == true) {
      continue;
    }
    final value = double.tryParse('${values['audioLevel']}');
    if (value != null && value >= 0 && value <= 1) return value;
  }
  return null;
}

/// Fast local feedback only. The meter never opens the microphone and cannot
/// change the send policy. Null means the server's speaker list is the fallback.
class LocalVoiceActivity {
  LocalVoiceActivity({
    required this.windows,
    required this.readSender,
    required this.onChanged,
    this.onLevel,
    this.sensitivity,
  });

  final bool windows;
  final Future<double?> Function() readSender;
  final void Function() onChanged;
  final void Function(double level)? onLevel;
  final int Function()? sensitivity;
  double _floor=.0008;
  static const _audio = MethodChannel('tuomeng/windows_audio');
  Timer? _poll, _release;
  int _epoch = 0;
  bool _active = false;
  bool _native = false;
  int _misses = 0;
  bool? _speaking;
  bool? get speaking => _speaking;

  void request(bool enabled) {
    if (enabled == _active) return;
    _active = enabled;
    final epoch = ++_epoch;
    _poll?.cancel();
    _release?.cancel();
    _speaking = null;
    _floor=.0008;
    onLevel?.call(0);
    _misses = 0;
    _native = false;
    if (windows) {
      unawaited(_configureWindows(epoch, enabled));
    } else if (enabled) {
      _schedule(epoch);
    }
  }

  Future<void> _configureWindows(int epoch, bool enabled) async {
    var native = false;
    try {
      native =
          await _audio
              .invokeMethod<bool>('enableMicrophoneActivity', enabled)
              .timeout(const Duration(milliseconds: 350)) ??
          false;
    } catch (_) {
      // Older runners may only support the WebRTC sender statistics.
    }
    if (!enabled || epoch != _epoch || !_active) return;
    _native = native;
    _schedule(epoch);
  }

  void _schedule(int epoch) {
    // One request at a time. Back off if a platform lacks level reports.
    final ms = _native ? 40 : (_misses >= 5 ? 1000 : 48);
    _poll = Timer(Duration(milliseconds: ms), () => unawaited(_sample(epoch)));
  }

  Future<double?> _read() async {
    if (!_native) return readSender();
    final rms = await _audio.invokeMethod<int>('takeMicrophoneActivity');
    return rms == null || rms < 0 ? null : rms / 32767;
  }

  Future<void> _sample(int epoch) async {
    if (epoch != _epoch) return;
    double? level;
    try {
      level = await _read().timeout(const Duration(milliseconds: 300));
    } catch (_) {
      // Missing readings must not close a call, repair a mic, or imply speech.
    }
    if (epoch != _epoch) return;
    if (level == null || !level.isFinite || level < 0 || level > 1) {
      onLevel?.call(0);
      if (++_misses >= 5) {
        _release?.cancel();
        _set(null);
        if (_native) {
          _native = false;
          _misses = 0;
          unawaited(_configureWindows(epoch, false));
        }
      }
    } else {
      _misses = 0;
      // Light on the first clear syllable. Hysteresis keeps the outline
      // steady through quiet syllables and brief pauses between words.
      onLevel?.call(level);
      // Use the post-processed microphone level. Adapt only to quiet samples
      // so a sustained vowel never teaches the meter to ignore the speaker.
      final amount=(sensitivity?.call()??50).clamp(0,100)/100;
      final base=.003+.018*(1-amount)*(1-amount);
      if(_speaking!=true && level<base){
        _floor = .90*_floor+.10*level;
      }
      final threshold = (2.25*_floor).clamp(base,base*2);
      if (level >= (_speaking == true ? threshold*.52 : threshold)) {
        _release?.cancel();
        _release = Timer(const Duration(milliseconds: 175), () {
          if (epoch == _epoch) _set(false);
        });
        _set(true);
      } else if (_speaking == null) {
        _set(false);
      }
    }
    if (epoch == _epoch) _schedule(epoch);
  }

  void _set(bool? value) {
    if (_speaking == value) return;
    _speaking = value;
    onChanged();
  }
}
