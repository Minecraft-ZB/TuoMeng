import 'dart:async';
import 'dart:convert';

import 'models.dart';

typedef _Reading = ({double? ms, int sequence, Timer expiry});

/// One voice channel only. Keep readings separate from tuomeng.state so
/// periodic updates cannot replay a mute action, including on older clients.
class MemberLatency {
  MemberLatency({required this.publish, required this.onChanged});

  static const topic = 'tuomeng.rtt.v1';
  static const interval = Duration(seconds: 2);
  static const lifetime = Duration(seconds: 7);
  final Future<void> Function(List<int>) publish;
  final void Function() onChanged;
  final _readings = <String, _Reading>{};
  final _recentPeers = <String>{};
  Timer? _notify;
  Timer? _cooldown;
  final _pending = <Object>{};
  int _sequence = 0;
  bool _shared = false;

  double? read(String id) => _readings[id]?.ms;

  static bool _valid(num ms) => ms.isFinite && ms > 0 && ms <= 60000;

  /// Driven only by the existing WebRTC sampler. No extra probes or mic access.
  void sample(String id, NetworkMetricsSnapshot sample, {required bool share}) {
    final value = sample.rttMs;
    final age = sample.updatedAt?.difference(DateTime.now()).abs();
    final ms = value != null && _valid(value) && (age == null || age < lifetime)
        ? value
        : null;
    if (ms != null || read(id) != null) _store(id, ms, 0);
    if (!share ||
        (ms == null && !_shared) ||
        _pending.length >= 2 ||
        _cooldown != null) {
      return;
    }
    _shared = ms != null;
    final token = Object();
    _pending.add(token);
    // Give a slow send one extra interval. If it still hasn't finished,
    // the next fresh sample can use the spare slot. Never queue old RTTs.
    _cooldown = Timer(interval, () {
      _cooldown = _pending.contains(token)
          ? Timer(interval, () => _cooldown = null)
          : null;
    });
    final payload = utf8.encode(
      jsonEncode({'senderId': id, 'seq': ++_sequence, 'rttMs': ms}),
    );
    unawaited(_send(token, payload));
  }

  Future<void> _send(Object token, List<int> payload) async {
    try {
      await publish(payload);
    } catch (_) {
      // Best effort. Voice and control messages must never wait for metrics.
    } finally {
      _pending.remove(token);
    }
  }

  /// The caller checks membership using the sender supplied by LiveKit.
  void receive(String sender, List<int> bytes) {
    if (sender.isEmpty ||
        bytes.isEmpty ||
        bytes.length > 256 ||
        _recentPeers.contains(sender)) {
      return;
    }
    try {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map<String, dynamic> ||
          data['senderId'] != sender ||
          !data.containsKey('rttMs')) {
        return;
      }
      final seq = data['seq'];
      final ms = data['rttMs'];
      if (seq is! int ||
          seq <= (_readings[sender]?.sequence ?? 0) ||
          (ms != null && (ms is! num || !_valid(ms)))) {
        return;
      }
      _store(sender, (ms as num?)?.toDouble(), seq);
      // Collapse a large channel's simultaneous reports into one UI update.
      _recentPeers.add(sender);
      if (_notify?.isActive != true) {
        _notify = Timer(const Duration(milliseconds: 200), () {
          _recentPeers.clear();
          onChanged();
        });
      }
    } on FormatException {
      // Truncated or malformed lossy messages do not extend a reading's life.
    }
  }

  void _store(String id, double? ms, int sequence) {
    _readings[id]?.expiry.cancel();
    // Measure from local receipt, independent of clock skew across devices.
    final expiry = Timer(lifetime, () {
      _readings.remove(id);
      if (ms != null) onChanged();
    });
    _readings[id] = (ms: ms, sequence: sequence, expiry: expiry);
  }

  void retain(String localId, bool Function(String) present) {
    _readings.removeWhere((id, reading) {
      if (id == localId || present(id)) return false;
      reading.expiry.cancel();
      _recentPeers.remove(id);
      return true;
    });
  }

  void clear() {
    for (final reading in _readings.values) {
      reading.expiry.cancel();
    }
    _readings.clear();
    _recentPeers.clear();
    _notify?.cancel();
    _cooldown?.cancel();
    _cooldown = null;
    _pending.clear();
    _shared = false;
  }
}
