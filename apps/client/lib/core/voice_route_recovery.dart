import 'dart:async';
import 'dart:io';

/// One instance per call, shared by the publisher and subscriber. A stale
/// connection must never obtain a grant belonging to a newer call.
class VoiceTicket {
  VoiceTicket(this.read, this.renew);
  final String Function() read;
  final Future<void> Function() renew;
  Future<void>? _refresh;

  Future<T> connect<T>(Future<T> Function(String grant) open) async {
    final initial = read();
    if (initial.isEmpty) throw StateError('Voice session ended');
    try {
      return await open(initial);
    } on WebSocketException catch (error) {
      // Dart's native handshake keeps the status separate from the message.
      // Older adapters can supply only the formatted status text.
      final expired = error.httpStatusCode != null
          ? error.httpStatusCode == HttpStatus.unauthorized
          : RegExp(
              r'\b(?:HTTP(?: status code)?|status)[: ]+401\b',
              caseSensitive: false,
            ).hasMatch(error.message);
      if (!expired) rethrow;
      if (read() == initial) {
        await (_refresh ??= renew().whenComplete(() => _refresh = null));
      }
      final replacement = read();
      if (replacement.isEmpty || replacement == initial) rethrow;
      return open(replacement);
    }
  }
}

/// Only a sustained, expensive fallback justifies a new connection. Probe a
/// fresh, authenticated path without touching the working media connection.
class DirectRecovery {
  DirectRecovery(this.probe, this.onBetter, this.onSlow);
  final Future<int?> Function() probe;
  final void Function() onBetter;
  final void Function() onSlow;
  Timer? _timer;
  int _step = 0, _success = 0, _epoch = 0;
  bool _fallback = false, _checking = false;
  double? _rtt;

  void fallback() => _fallback = true;

  void sample(double? ms) {
    if (!_fallback) return;
    _rtt = ms;
    if (ms == null || ms < 150) {
      _timer?.cancel();
      _timer = null;
      _step = _success = 0;
      return;
    }
    if (_checking || _timer != null) return;
    final seconds = _success > 0 ? 5 : const [15, 30, 60, 120][_step];
    _timer = Timer(Duration(seconds: seconds), () => _check(_epoch));
  }

  Future<void> _check(int epoch) async {
    _timer = null;
    _checking = true;
    if (_step == 0 && _success == 0) onSlow();
    int? elapsed;
    try {
      elapsed = await probe().timeout(const Duration(seconds: 5));
    } catch (_) {
      // Probe failure leaves the active connection alone.
    }
    if (epoch != _epoch) return;
    _checking = false;
    if ((_rtt ?? 0) < 150) return;
    if (elapsed != null && elapsed + 40 < (_rtt ?? 0)) {
      if (++_success >= 2) {
        stop();
        onBetter();
        return;
      }
    } else {
      _success = 0;
      if (_step < 3) _step++;
    }
    sample(_rtt);
  }

  void stop() {
    _epoch++;
    _timer?.cancel();
    _timer = null;
    _fallback = _checking = false;
    _success = _step = 0;
    _rtt = null;
  }
}
