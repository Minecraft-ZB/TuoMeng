import 'dart:math' as math;

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'screen_share_policy.dart';

typedef _Stream = (int, String, Object?);
typedef _Frames = (int, int, int, int, int);

/// Video-only congestion is directional. Poor decoding on this device must
/// never lower its outgoing presentation, or affect a different viewer.
class ScreenShareFlow {
  final _up = _Load();
  final _down = _Load();
  final _incoming = <_Stream, _Frames>{};
  bool get limitSender => _up.level > 0;
  bool get limitWatcher => _down.level > 0;

  lk.VideoQuality quality(ShareWatchQuality choice, VideoBudget voice) {
    if (voice != VideoBudget.normal ||
        choice == ShareWatchQuality.low ||
        choice == ShareWatchQuality.auto && _down.level == 2) {
      return lk.VideoQuality.LOW;
    }
    if (choice == ShareWatchQuality.medium ||
        choice == ShareWatchQuality.auto && _down.level == 1) {
      return lk.VideoQuality.MEDIUM;
    }
    return lk.VideoQuality.HIGH;
  }

  void resetViewer() {
    _down.reset();
    _incoming.clear();
  }

  void resetSender() => _up.reset();

  /// Return true only when a policy transition requires a subscriber update.
  bool sample(
    List<List<rtc.StatsReport>> reports, {
    required bool sending,
    required bool receiving,
  }) {
    final before = (_up.level, _down.level);
    final next = <_Stream, _Frames>{};
    var up = 0, down = 0;
    for (final (index, connection) in reports.indexed) {
      for (final item in connection) {
        final v = item.values;
        if ((v['kind'] ?? v['mediaType']) != 'video') continue;
        if (sending && item.type == 'remote-inbound-rtp') {
          final lost = v['fractionLost'];
          if (lost is num && lost.isFinite) {
            up = math.max(
              up,
              lost >= 0.12
                  ? 2
                  : lost >= 0.04
                  ? 1
                  : 0,
            );
          }
        }
        if (!receiving || item.type != 'inbound-rtp') continue;
        int value(String field) {
          final n = v[field];
          return n is num && n.isFinite ? n.toInt() : 0;
        }

        final key = (index, item.id, v['ssrc']);
        final current = (
          value('packetsReceived'),
          value('packetsLost'),
          value('framesDecoded'),
          value('framesDropped'),
          value('freezeCount'),
        );
        next[key] = current;
        final prev = _incoming[key];
        if (prev == null) continue;
        final received = current.$1 - prev.$1, lost = current.$2 - prev.$2;
        final decoded = current.$3 - prev.$3, dropped = current.$4 - prev.$4;
        // A high NACK count can coexist with normal decoding after repair.
        // Require actual playback distress before overruling automatic HD.
        final frozen = current.$5 > prev.$5;
        final stalled = v['framesDecoded'] is num &&
            decoded == 0 && received >= 10;
        if (frozen || stalled) down = 2;
        if (v['framesDecoded'] is num && decoded >= 0 && decoded <= 4 &&
            received >= 0 && lost > 0 && received + lost >= 20) {
          final ratio = lost / (lost + received);
          down = math.max(
            down,
            ratio >= 0.12
                ? 2
                : ratio >= 0.035
                ? 1
                : 0,
          );
        }
        if (decoded >= 0 && dropped > 0 && decoded + dropped >= 5) {
          final ratio = dropped / (decoded + dropped);
          down = math.max(
            down,
            ratio >= 0.32
                ? 2
                : ratio >= 0.12
                ? 1
                : 0,
          );
        }
      }
    }
    _incoming
      ..clear()
      ..addAll(next);
    if (sending) _up.sample(up);
    if (receiving) _down.sample(down, oneStep: true);
    return before != (_up.level, _down.level);
  }

  ShareEncoding protectSender(ShareEncoding desired) {
    if (!limitSender || !desired.active) return desired;
    return (
      active: true,
      bitrate: math.min(desired.bitrate, _up.level == 1 ? 1500000 : 700000),
      fps: math.min(desired.fps, _up.level == 1 ? 20 : 12),
      scale: desired.scale,
    );
  }
}

/// Require two degraded samples. Recover one step per six clean samples.
class _Load {
  int level = 0, _poor = 0, _clean = 0;
  void reset() {
    level = _poor = _clean = 0;
  }

  void sample(int pressure, {bool oneStep = false}) {
    if (pressure > level) {
      _clean = 0;
      if (++_poor >= 2) {
        level = oneStep ? level + 1 : pressure;
        _poor = 0;
      }
    } else if (pressure < level) {
      _poor = 0;
      if (++_clean >= 6) {
        level--;
        _clean = 0;
      }
    } else {
      _clean = _poor = 0;
    }
  }
}
