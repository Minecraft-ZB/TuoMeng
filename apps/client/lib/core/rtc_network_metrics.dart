import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'models.dart';

/// Each connection owns its own report IDs. Keep the primary media path
/// first, and read the publisher too when LiveKit uses two connections.
class RtcNetworkMonitor {
  RtcNetworkMonitor({
    required this.connections,
    required this.microphoneEnabled,
    required this.onSample,
  });

  final Iterable<rtc.RTCPeerConnection> Function() connections;
  final bool Function() microphoneEnabled;
  final void Function(NetworkMetricsSnapshot) onSample;
  final _sampler = RtcMetricsSampler();
  Timer? _timer;
  bool _polling = false;
  int _micRevision = 0;

  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_poll()),
    );
    unawaited(_poll());
  }

  void resetSender() {
    ++_micRevision;
    _sampler.resetSender();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    resetSender();
  }

  Future<List<rtc.StatsReport>> _read(rtc.RTCPeerConnection pc) async {
    try {
      return await pc.getStats().timeout(const Duration(milliseconds: 1500));
    } catch (_) {
      // A publisher may still be connecting while the subscriber is live.
      return const [];
    }
  }

  Future<void> _poll() async {
    if (_polling || _timer == null) return;
    _polling = true;
    final owner = _timer;
    final revision = _micRevision;
    try {
      final reports = await Future.wait(connections().toSet().map(_read));
      if (owner != _timer) return;
      onSample(
        _sampler.sample(
          reports,
          sending: revision == _micRevision && microphoneEnabled(),
        ),
      );
    } catch (_) {
      // Missing data must not terminate a call or leave a frozen reading.
      resetSender();
      if (owner == _timer) onSample(const NetworkMetricsSnapshot());
    } finally {
      _polling = false;
    }
  }
}

double? _number(Object? raw) {
  final value = raw is num ? raw.toDouble() : double.tryParse('$raw');
  return value != null && value.isFinite && value >= 0 ? value : null;
}

bool _yes(Object? value) => value == true || value == 'true' || value == 1;

// At startup some WebRTC implementations report 0 before any response.
double? _rttSeconds(Object? raw) {
  final seconds = _number(raw);
  return seconds != null && seconds > 0 && seconds <= 60 ? seconds : null;
}

double? _iceRtt(List<rtc.StatsReport> reports) {
  final selectedIds = {
    for (final report in reports)
      if (report.type == 'transport') report.values['selectedCandidatePairId'],
  }..removeWhere((id) => id == null || id == '');
  var hasSelection = false;
  double? selected;
  double? nominated;
  var nominations = 0;
  for (final report in reports) {
    if (report.type != 'candidate-pair') continue;
    final values = report.values;
    final state = values['state'];
    if (state != null && state != 'succeeded') continue;
    final rtt = _rttSeconds(values['currentRoundTripTime']);
    if (selectedIds.isNotEmpty) {
      if (selectedIds.contains(report.id) && rtt != null) return rtt;
    } else if (_yes(values['selected'])) {
      hasSelection = true;
      selected = rtt;
    } else if (_yes(values['nominated'])) {
      nominations++;
      nominated = rtt;
    }
  }
  return hasSelection ? selected : (nominations == 1 ? nominated : null);
}

typedef _Counter = ({double bytes, double timestampUs});
typedef _Stream = (int, String, String);

/// WebRTC on Windows, Android and iOS returns microsecond timestamps in
/// flutter_webrtc 1.8.0. Only count audio RTP payload, excluding ICE, data,
/// transport headers, video, and any configured encoder bitrate.
class RtcMetricsSampler {
  Map<_Stream, _Counter> _previous = {};

  void resetSender() => _previous.clear();

  NetworkMetricsSnapshot sample(
    List<List<rtc.StatsReport>> connections, {
    required bool sending,
  }) {
    final next = <_Stream, _Counter>{};
    double? ice;
    double? rtcp;
    double? jitter;
    double? remoteJitter;
    double? remoteLoss;
    double? kbps;
    double received = 0;
    double lost = 0;
    for (final (index, reports) in connections.indexed) {
      ice ??= _iceRtt(reports);
      final lookup = {for (final report in reports) report.id: report.values};
      for (final report in reports) {
        final values = report.values;
        final local = lookup[values['localId']];
        final kind =
            values['kind'] ??
            values['mediaType'] ??
            local?['kind'] ??
            local?['mediaType'];
        final codec = lookup[values['codecId']]?['mimeType'];
        if (kind != 'audio' &&
            !(kind == null && codec is String && codec.startsWith('audio/'))) {
          continue;
        }
        switch (report.type) {
          case 'outbound-rtp':
            if (!sending || values['active'] == false) continue;
            final bytes = _number(values['bytesSent']);
            final time = report.timestamp;
            if (bytes == null || !time.isFinite || time < 0) continue;
            final id = (index, report.id, '${values['ssrc']}');
            next[id] = (bytes: bytes, timestampUs: time);
            final prev = _previous[id];
            if (prev == null || bytes < prev.bytes) continue;
            final elapsed = time - prev.timestampUs;
            if (elapsed <= 0 || elapsed > 5000000) continue;
            final rate = (bytes - prev.bytes) * 8000 / elapsed;
            if (rate.isFinite) kbps = (kbps ?? 0) + rate;
          case 'remote-inbound-rtp':
          case 'remote-outbound-rtp':
            if (_number(values['roundTripTimeMeasurements']) != 0) {
              rtcp ??= _rttSeconds(values['roundTripTime']);
            }
            if (report.type == 'remote-inbound-rtp') {
              remoteJitter ??= _number(values['jitter']);
              final fraction = _number(values['fractionLost']);
              if (fraction != null && fraction <= 1) {
                remoteLoss ??= fraction * 100;
              }
            }
          case 'inbound-rtp':
            final count = _number(values['packetsReceived']);
            final missing = _number(values['packetsLost']);
            if (count != null && missing != null) {
              received += count;
              lost += missing;
            }
            final current = _number(values['jitter']);
            if (current != null && (jitter == null || current > jitter)) {
              jitter = current;
            }
        }
      }
    }
    _previous = next;
    final rtt = ice ?? rtcp;
    final jitterSec = jitter ?? remoteJitter;
    final total = received + lost;
    return NetworkMetricsSnapshot(
      rttMs: rtt == null ? null : rtt * 1000,
      jitterMs: jitterSec == null ? null : jitterSec * 1000,
      packetLossPercent: total > 0 ? lost / total * 100 : remoteLoss,
      sendKbps: kbps,
      updatedAt: DateTime.now(),
    );
  }
}
