import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'models.dart';
import 'microphone_flow.dart';
import 'diagnostics.dart';

/// Each connection owns its own report IDs. Keep the primary media path
/// first, and read the publisher too when LiveKit uses two connections.
class RtcNetworkMonitor {
  RtcNetworkMonitor({
    required this.connections,
    required this.microphoneEnabled,
    required this.onSample,
    this.publisher,
    this.onPublisherStats,
    this.shareAudioIds,
    this.onVideoStats,
  });

  final Iterable<rtc.RTCPeerConnection> Function() connections;
  final bool Function() microphoneEnabled;
  final void Function(NetworkMetricsSnapshot) onSample;
  final rtc.RTCPeerConnection? Function()? publisher;
  final void Function(List<rtc.StatsReport> stats, int? pulse)?
  onPublisherStats;
  final Set<String> Function()? shareAudioIds;
  final void Function(List<List<rtc.StatsReport>> reports)? onVideoStats;
  final _sampler = RtcMetricsSampler();
  final _window = <double>[];
  int? _lastSummary, _lastAlert;
  String? _lastRoute;
  double? _previousRtt;
  String? _transport, _candidate;
  Timer? _timer;
  bool _polling = false;
  int _micRevision = 0;
  final _clock = Stopwatch()..start();
  int? _lastPoll;
  int _empty = 0;
  String? _failure;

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
    _lastPoll = null;
    _lastSummary = _lastAlert = null;
    _previousRtt = null;
    _lastRoute = null;
    _window.clear();
    _empty = 0;
    _sampler.resetReceiver();
    resetSender();
  }

  Future<List<rtc.StatsReport>> _read(rtc.RTCPeerConnection pc) async {
    try {
      return await pc.getStats().timeout(const Duration(milliseconds: 1500));
    } catch (e) {
      _failure = Diagnostics.code(e);
      // A publisher may still be connecting while the subscriber is live.
      return const [];
    }
  }

  Future<void> _poll() async {
    if (_polling || _timer == null) return;
    _polling = true;
    final owner = _timer;
    final revision = _micRevision;
    _failure = null;
    try {
      final peers = connections().toSet().toList();
      final pc = publisher?.call();
      final index = pc == null ? -1 : peers.indexWhere((p) => identical(p, pc));
      final pulse = index >= 0 && microphoneEnabled() ? capturePulse() : null;
      final raw = await Future.wait(peers.map(_read));
      final frames = await pulse;
      if (owner != _timer) return;
      final ids = shareAudioIds?.call();
      final reports = ids == null || ids.isEmpty
          ? raw
          : raw.map((list) => withoutSharedAudio(list, ids)).toList();
      final sending = revision == _micRevision && microphoneEnabled();
      onPublisherStats?.call(
        sending && index >= 0 && identical(pc, publisher?.call())
            ? reports[index]
            : const [],
        frames,
      );
      final sample = _sampler.sample(reports, sending: sending);
      _transport = _candidate = null;
      for (final list in reports) {
        final ids = {for (final entry in list) entry.id:entry.values};
        final selected = list.where((r) => r.type == 'transport')
            .map((r) => r.values['selectedCandidatePairId']).nonNulls.toSet();
        for (final r in list.where((r) => r.type == 'candidate-pair')) {
          if (!selected.contains(r.id) && !(selected.isEmpty && _yes(r.values['selected']))) continue;
          final local = ids[r.values['localCandidateId']];
          _transport ??= local?['protocol']?.toString().toLowerCase();
          _candidate ??= local?['candidateType']?.toString().toLowerCase();
        }
      }
      onSample(sample);
      _report(sample, reports.every((s) => s.isEmpty));
      // An optional video meter must not reset a healthy microphone sampler.
      try {
        onVideoStats?.call(raw);
      } catch (e) {
        Diagnostics.issue('videoStats', e);
      }
    } catch (e) {
      // Missing data must not terminate a call or leave a frozen reading.
      resetSender();
      if (owner == _timer) {
        _failure = Diagnostics.code(e);
        _sampler.resetReceiver();
        onSample(const NetworkMetricsSnapshot());
        _report(const NetworkMetricsSnapshot(), true);
      }
    } finally {
      _polling = false;
    }
  }

  /// Preserve transport and codec reports while excluding the separate
  /// loopback audio SSRC from microphone bitrate, health and loss accounting.
  static List<rtc.StatsReport> withoutSharedAudio(
    List<rtc.StatsReport> reports,
    Set<String> ids,
  ) {
    final skip = <String>{};
    for (final r in reports) {
      if (ids.contains(r.values['trackIdentifier'])) skip.add(r.id);
    }
    for (final r in reports) {
      if (skip.contains(r.values['mediaSourceId']) ||
          skip.contains(r.values['trackId'])) {
        skip.add(r.id);
      }
    }
    return reports.where((r) =>
      !skip.contains(r.id) && !skip.contains(r.values['localId'])
    ).toList();
  }

  // Missing WebRTC reports and a late timer are useful clues. A quiet room,
  // a muted microphone or a missing RTT alone are not proof of an outage.
  void _report(NetworkMetricsSnapshot s, bool empty) {
    final log = Diagnostics.instance;
    if (log == null || !log.enabled) return;
    final time = _clock.elapsedMilliseconds;
    final gap = _lastPoll == null ? null : time - _lastPoll!;
    _lastPoll = time;
    final wasMissing = _empty >= 3;
    _empty = empty ? _empty + 1 : 0;
    if (_empty == 3 || (gap ?? 0) > 3000 || (wasMissing && !empty)) {
      Diagnostics.event('voice.gap', {
        'phase': wasMissing && !empty
            ? 'restored'
            : empty
            ? 'missing'
            : 'stalled',
        'reason': 'stats',
        'sampleMs': ?gap,
        'missing': _empty,
        'code': ?_failure,
      }, level: wasMissing && !empty ? 'info' : 'warn');
    }
    num? round(double? n) =>
        n == null || !n.isFinite ? null : (n * 100).round() / 100;
    final loss = _sampler.intervalLossPct;
    final rtt = s.rttMs;
    if (rtt != null) _window.add(rtt);
    final alert = (loss ?? 0) >= 3 || (rtt ?? 0) >= 500 ||
        (rtt != null && _previousRtt != null && (rtt - _previousRtt!).abs() >= 150);
    final changed = log.route != _lastRoute;
    _previousRtt = rtt;
    _lastRoute = log.route;
    final summary = _lastSummary == null || time - _lastSummary! >= 60000;
    final urgent = alert && (_lastAlert == null || time - _lastAlert! >= 5000);
    if (!summary && !changed && !urgent && !(wasMissing && !empty)) return;
    if (urgent) _lastAlert = time;
    final sorted = _window.toList()..sort();
    if (summary || changed) {
      _lastSummary = time;
      _window.clear();
    }
    Diagnostics.event(
      'voice.quality',
      {
        'rttMs': ?round(s.rttMs),
        if (sorted.isNotEmpty) 'p50Ms': round(sorted[(sorted.length-1) ~/ 2]),
        if (sorted.isNotEmpty) 'p95Ms': round(sorted[((sorted.length-1)*.95).round()]),
        'transport': ?_transport,
        'candidate': ?_candidate,
        'lossPct': ?round(loss),
        'jitterMs': ?round(s.jitterMs),
        'sendKbps': ?round(s.sendKbps),
        'recvKbps': ?round(_sampler.recvKbps),
        'packetLoss': ?_sampler.intervalLost,
        'route': log.route,
        'sampleMs': ?gap,
        if (empty) 'missing': _empty,
        'code': ?_failure,
      },
      level: alert ? 'warn' : 'info',
    );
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
typedef _Inbound = ({double? bytes, double? count, double? lost, double time});
typedef _Stream = (int, String, String);

/// WebRTC on Windows, Android and iOS returns microsecond timestamps in
/// flutter_webrtc 1.8.0. Only count audio RTP payload, excluding ICE, data,
/// transport headers, video, and any configured encoder bitrate.
class RtcMetricsSampler {
  Map<_Stream, _Counter> _previous = {};
  Map<_Stream, _Inbound> _incoming = {};
  double? recvKbps;
  double? intervalLossPct;
  int? intervalLost;

  void resetReceiver() {
    _incoming.clear();
    recvKbps = null;
    intervalLossPct = null;
    intervalLost = null;
  }

  void resetSender() => _previous.clear();

  NetworkMetricsSnapshot sample(
    List<List<rtc.StatsReport>> connections, {
    required bool sending,
  }) {
    final next = <_Stream, _Counter>{};
    final incoming = <_Stream, _Inbound>{};
    double? down;
    double fresh = 0;
    double dropped = 0;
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
            final id = (index, report.id, '${values['ssrc']}');
            final prev = _incoming[id];
            final bytes = _number(values['bytesReceived']);
            final time = report.timestamp;
            incoming[id] = (
              bytes: bytes,
              count: count,
              lost: missing,
              time: time,
            );
            // Compare each source with itself. A new member, a departed
            // source or a reset counter cannot manufacture a loss spike.
            if (prev != null &&
                time > prev.time &&
                time - prev.time <= 5000000) {
              if (bytes != null && prev.bytes != null && bytes >= prev.bytes!) {
                down =
                    (down ?? 0) +
                    (bytes - prev.bytes!) * 8000 / (time - prev.time);
              }
              if (count != null &&
                  missing != null &&
                  prev.count != null &&
                  prev.lost != null &&
                  count >= prev.count! &&
                  missing >= prev.lost!) {
                fresh += count - prev.count!;
                dropped += missing - prev.lost!;
              }
            }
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
    _incoming = incoming;
    recvKbps = down;
    intervalLossPct = fresh + dropped > 0
        ? dropped / (fresh + dropped) * 100
        : null;
    intervalLost = fresh + dropped > 0 ? dropped.toInt() : null;
    final rtt = ice ?? rtcp;
    final jitterSec = jitter ?? remoteJitter;
    final total = received + lost;
    return NetworkMetricsSnapshot(
      rttMs: rtt == null ? null : rtt * 1000,
      jitterMs: jitterSec == null ? null : jitterSec * 1000,
      packetLossPercent: intervalLossPct ?? remoteLoss ??
          (total > 0 && _incoming.isNotEmpty ? lost / total * 100 : null),
      sendKbps: kbps,
      updatedAt: DateTime.now(),
    );
  }
}
