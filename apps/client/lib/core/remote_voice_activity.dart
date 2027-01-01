import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

/// A single receiver stats sample covers every participant on the connection.
/// Unmapped streams must never light up a different user's avatar.
Map<String, double> receiverLevels(
  List<rtc.StatsReport> reports,
  Map<String, String> tracks, {
  Map<String, double>? byTrack,
}) {
  final links = <String, String>{};
  for (final report in reports) {
    if (report.type != 'track') continue;
    final identifier = report.values['trackIdentifier'];
    if (identifier is String) links[report.id] = identifier;
  }
  final levels = <String, double>{};
  for (final report in reports) {
    final data = report.values;
    if (report.type != 'inbound-rtp' ||
        (data['kind'] ?? data['mediaType']) != 'audio') {
      continue;
    }
    final track = data['trackIdentifier'] ?? links[data['trackId']];
    if (track is! String) continue;
    final identity = tracks[track];
    if (identity == null) continue;
    final v = data['audioLevel'];
    final level = v is num ? v.toDouble() : double.tryParse('$v');
    if (level == null || !level.isFinite || level < 0 || level > 1) continue;
    if (level > (levels[identity] ?? -1)) levels[identity] = level;
    if (byTrack != null && level > (byTrack[track] ?? -1)) {
      byTrack[track] = level;
    }
  }
  return levels;
}

/// Fast visual feedback. Null means that the client exposes no usable level
/// for this exact track, so the SDK's active-speaker list remains authoritative.
class RemoteVoiceActivity {
  RemoteVoiceActivity({
    required this.read,
    required this.onChanged,
    this.onLevels,
  });
  final Future<List<rtc.StatsReport>> Function() read;
  final void Function() onChanged;
  final void Function(Map<String, double> byTrack)? onLevels;
  Map<String, String> _tracks = const {};
  Map<String, bool> _speaking = const {};
  final _hold = <String, DateTime>{};
  bool? speaking(String id) => _speaking[id];
  Timer? _next;
  int _revision = 0;
  int _misses = 0;
  bool _reading = false;
  void watch(Map<String, String> tracks) {
    if (mapEquals(_tracks, tracks)) return;
    _next?.cancel();
    _revision++;
    _misses = 0;
    final keep = {
      for (final t in tracks.keys)
        if (_tracks[t] == tracks[t]) tracks[t]!,
    };
    _tracks = Map.unmodifiable(tracks);
    _hold.removeWhere((id, _) => !keep.contains(id));
    _speaking = {
      for (final item in _speaking.entries)
        if (keep.contains(item.key)) item.key: item.value,
    };
    if (!_reading && _tracks.isNotEmpty) _next = Timer(Duration.zero, _sample);
  }

  void stop() => watch(const {});

  Future<void> _sample() async {
    _reading = true;
    final revision = _revision;
    List<rtc.StatsReport> reports;
    try {
      reports = await read().timeout(const Duration(milliseconds: 500));
    } catch (_) {
      reports = const [];
    } finally {
      _reading = false;
    }
    if (_tracks.isEmpty) return;
    if (_revision != revision) {
      _next = Timer(Duration.zero, _sample);
      return;
    }
    final byTrack = <String, double>{};
    final levels = receiverLevels(reports, _tracks, byTrack: byTrack);
    final now = DateTime.now();
    final next = <String, bool>{};
    for (final sample in levels.entries) {
      final id = sample.key;
      final voiced = sample.value >= (_speaking[id] == true ? .005 : .009);
      if (voiced) _hold[id] = now.add(const Duration(milliseconds: 140));
      next[id] = voiced || (_hold[id]?.isAfter(now) ?? false);
    }
    if (levels.isEmpty) {
      _misses++;
    } else {
      _misses = 0;
    }
    // Older receivers lack audioLevel. Probe infrequently until it returns.
    _next = Timer(Duration(milliseconds: _misses < 4 ? 48 : 1000), _sample);
    onLevels?.call(byTrack);
    if (!mapEquals(next, _speaking)) {
      _speaking = next;
      onChanged();
    }
  }
}
