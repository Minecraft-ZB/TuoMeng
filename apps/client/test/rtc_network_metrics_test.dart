import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/rtc_network_metrics.dart';

rtc.StatsReport _report(
  String id,
  String type,
  Map<String, dynamic> values, [
  double us = 1000000,
]) => rtc.StatsReport(id, type, us, values);

rtc.StatsReport _audio(int bytes, double time, {int ssrc = 4}) =>
    _report('voice', 'outbound-rtp', {
      'mediaType': 'audio',
      'bytesSent': bytes,
      'ssrc': ssrc,
      'targetBitrate': 64000,
    }, time);

class _Connection implements rtc.RTCPeerConnection {
  _Connection(this.read);
  final Future<List<rtc.StatsReport>> Function() read;
  @override
  Future<List<rtc.StatsReport>> getStats([rtc.MediaStreamTrack? track]) =>
      read();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'diagnostics compare received counters per stream across silence, mute and participant changes',
    () {
      final sampler = RtcMetricsSampler();
      rtc.StatsReport audio(
        String id,
        int count,
        int lost,
        int bytes,
        double time,
      ) => _report(id, 'inbound-rtp', {
        'kind': 'audio',
        'packetsReceived': count,
        'packetsLost': lost,
        'bytesReceived': bytes,
      }, time);
      sampler.sample([
        [
          audio('a', 10000, 900, 20000, 1000000),
          audio('b', 3000, 40, 5000, 1000000),
        ],
      ], sending: true);
      expect(sampler.recvKbps, isNull);
      expect(sampler.intervalLossPct, isNull);
      sampler.resetSender();
      sampler.sample([
        [
          audio('b', 3099, 41, 9000, 2000000),
          audio('new', 500, 200, 40000, 2000000),
        ],
      ], sending: false);
      expect(sampler.recvKbps, 32);
      expect(sampler.intervalLossPct, 1);
      expect(sampler.intervalLost, 1);
      sampler.sample([
        [audio('b', 3099, 41, 9000, 3000000)],
      ], sending: false);
      expect(sampler.recvKbps, 0);
      expect(sampler.intervalLost, isNull);
      sampler.sample([
        [audio('b', 10, 3, 800, 4000000)],
      ], sending: false);
      expect(sampler.recvKbps, isNull);
      expect(sampler.intervalLossPct, isNull);
      sampler.resetReceiver();
      sampler.sample([
        [audio('b', 20, 8, 1500, 5000000)],
      ], sending: false);
      expect(sampler.intervalLossPct, isNull);
    },
  );

  test('uninitialized zero RTT stays unknown and cannot hide valid RTCP', () {
    final sampler = RtcMetricsSampler();
    final reports = [
      _report('ice', 'candidate-pair', {
        'selected': true,
        'currentRoundTripTime': 0,
      }),
      _report('startup', 'remote-inbound-rtp', {
        'kind': 'audio',
        'roundTripTime': 0,
      }),
    ];
    expect(sampler.sample([reports], sending: false).rttMs, isNull);
    reports.add(
      _report('response', 'remote-outbound-rtp', {
        'kind': 'audio',
        'roundTripTime': .0005,
      }),
    );
    expect(sampler.sample([reports], sending: false).rttMs, .5);
  });

  test('selected media path wins even before publishing a microphone', () {
    final sample = RtcMetricsSampler().sample([
      [
        _report('old', 'candidate-pair', {
          'nominated': true,
          'currentRoundTripTime': .98,
        }),
        _report('chosen', 'candidate-pair', {
          'state': 'succeeded',
          'currentRoundTripTime': '0.041',
        }),
        _report('ice', 'transport', {'selectedCandidatePairId': 'chosen'}),
        _report('down', 'inbound-rtp', {
          'kind': 'audio',
          'jitter': .004,
          'packetsReceived': 98,
          'packetsLost': 2,
        }),
      ],
      [
        _report('chosen', 'candidate-pair', {
          'selected': true,
          'currentRoundTripTime': .4,
        }),
        _report('rtcp', 'remote-inbound-rtp', {
          'kind': 'audio',
          'roundTripTime': .2,
        }),
      ],
    ], sending: false);
    expect(sample.rttMs, 41);
    expect(sample.jitterMs, 4);
    expect(sample.packetLossPercent, 2);
    expect(sample.sendKbps, isNull);
  });

  test(
    'use audio RTCP when no selected pair is measurable, never fabricate zero',
    () {
      final sampler = RtcMetricsSampler();
      final reports = [
        _report('ice', 'candidate-pair', {
          'state': 'failed',
          'selected': true,
          'currentRoundTripTime': .4,
        }),
        _report('unselected', 'candidate-pair', {'currentRoundTripTime': .8}),
        _report('rtcp', 'remote-inbound-rtp', {
          'kind': 'audio',
          'roundTripTime': .042,
          'roundTripTimeMeasurements': 0,
        }),
        _report('non-audio', 'remote-inbound-rtp', {
          'kind': 'video',
          'roundTripTime': .2,
        }),
      ];
      expect(sampler.sample([reports], sending: false).hasSamples, isFalse);
      reports.addAll([
        _audio(100, 1000),
        _report('rx', 'remote-inbound-rtp', {
          'localId': 'voice',
          'roundTripTime': .032,
          'fractionLost': .05,
        }),
      ]);
      final sample = sampler.sample([reports], sending: true);
      expect(sample.rttMs, 32);
      expect(sample.packetLossPercent, 5);
      expect(sampler.sample([[]], sending: true).rttMs, isNull);
    },
  );

  test(
    'real audio payload delta in kbps excludes video and transport traffic',
    () {
      final sampler = RtcMetricsSampler();
      double? measure(
        int bytes,
        double time, {
        bool sending = true,
        int ssrc = 4,
      }) => sampler.sample([
        [
          _audio(bytes, time, ssrc: ssrc),
          _report('video', 'outbound-rtp', {
            'kind': 'video',
            'bytesSent': time,
          }, time),
          _report('network', 'transport', {'bytesSent': time}, time),
        ],
      ], sending: sending).sendKbps;
      expect(measure(1000, 1000000), isNull);
      expect(measure(7000, 2500000), 32);
      expect(measure(7000, 3500000), 0);
      expect(measure(2, 4500000), isNull);
      expect(measure(30, 4500000), isNull);
      expect(measure(3030, 5500000, sending: false), isNull);
      expect(measure(6030, 6500000), isNull);
      expect(measure(9030, 7500000), 24);
      expect(measure(12030, 8500000, ssrc: 5), isNull);
      expect(measure(18030, 15500000, ssrc: 5), isNull);
    },
  );

  testWidgets(
    'poll once per connection, survive failures, drop late results after leaving',
    (tester) async {
      final samples = <NetworkMetricsSnapshot>[];
      final pending = Completer<List<rtc.StatsReport>>();
      int calls = 0;
      final primary = _Connection(() async {
        calls++;
        if (calls > 1) return pending.future;
        return [
          _report('p', 'candidate-pair', {
            'nominated': true,
            'currentRoundTripTime': .024,
          }),
        ];
      });
      final failed = _Connection(
        () async => throw StateError('still connecting'),
      );
      final monitor = RtcNetworkMonitor(
        connections: () => [primary, primary, failed],
        microphoneEnabled: () => false,
        onSample: samples.add,
      )..start();
      addTearDown(monitor.stop);
      await tester.pump();
      expect(samples.single.rttMs, 24);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
      monitor.stop();
      pending.complete([]);
      await tester.pump(const Duration(seconds: 3));
      expect(samples, hasLength(1));
      expect(calls, 2);
    },
  );
}
