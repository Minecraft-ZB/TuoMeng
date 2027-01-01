import 'dart:math' as math;

/// One instance per subscribed microphone. The manual volume stays separate
/// so neither the learned gain nor another speaker can overwrite the slider.
class TeammateBalance {
  double _gain = 1;
  double _peak = 0;
  int? _lastVoice;
  int? _speechStart;
  int? _lastSample;
  int _settleUntil = 0;

  double get gain => _gain;

  /// WebRTC's inbound audioLevel includes the last native playout gain.
  /// Discard the previous peak window after each successful native write.
  void applied(int nowMs) => _settleUntil = nowMs + 220;

  /// Returns true only when a native volume change is warranted.
  bool observe({
    required int nowMs,
    required double? level,
    required double appliedVolume,
    required bool speaking,
  }) {
    if (appliedVolume <= 0 || !appliedVolume.isFinite) return false;
    if (nowMs < _settleUntil) return false;
    if (level == null || !level.isFinite || level < 0 || level > 1) {
      _speechStart = null;
      // Lost level reports must not leave a permanent boost or attenuation.
      if (_lastSample == null || nowMs - _lastSample! < 600) return false;
      _peak = 0;
      _lastVoice = null;
      return _setGain(1);
    }
    _lastSample = nowMs;
    final input = (level / appliedVolume).clamp(0.0, 1.0);
    if (input < .012) {
      if (_lastVoice != null && nowMs - _lastVoice! < 150) return false;
      _speechStart = null;
      // Never chase room tone. Retain attenuation across breaths but remove
      // any boost once speech has stopped.
      return _gain > 1 && _setGain(1);
    }

    final elapsed = _lastVoice == null ? 0 : nowMs - _lastVoice!;
    _lastVoice = nowMs;
    // Follow stronger syllables quickly. Let the peak fall slowly to avoid
    // treating every word ending as a new, quieter voice.
    _peak = math.max(input, _peak * math.exp(-elapsed / 1800));
    if (speaking) {
      _speechStart ??= nowMs;
    } else {
      _speechStart = null;
    }
    final voiced = _speechStart != null && nowMs - _speechStart! >= 350;
    // A soft target keeps some dynamics. Quiet sounds need sustained voice
    // activity from the SFU before any positive gain is allowed.
    final desired = math
        .pow(.10 / _peak, .8)
        .toDouble()
        .clamp(.20, voiced ? 1.65 : 1.0);
    var next = desired < _gain
        ? _gain + .74 * (desired - _gain)
        : math.min(desired, _gain * 1.12);
    if (!speaking) next = math.min(next, 1);
    // Respond to a clipped or near-clipped read in one step. This operates
    // on received meter windows, not on individual PCM samples.
    if (level >= .75) next = math.min(next, _gain * .55 / level);
    return _setGain(next.clamp(.20, 1.65));
  }

  bool _setGain(double next) {
    if (next == _gain || (next != 1 && (next / _gain - 1).abs() < .05)) {
      return false;
    }
    _gain = next;
    return true;
  }
}
