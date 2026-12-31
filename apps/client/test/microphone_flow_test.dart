import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:tuomeng/core/microphone_flow.dart';

void main() {
  late MicrophoneFlow guard;
  setUp(() => guard = MicrophoneFlow());
  MicFlowIssue? tick(
    int sec, {
    bool peers = true,
    int bytes = 20,
    int packets = 2,
    int? frames,
    double? duration,
    double energy = 0,
    String stream = 'a',
    String track = 'input',
    bool source = true,
  }) {
    final time = sec * 1000000.0;
    return guard.observe(
      [
        rtc.StatsReport(stream, 'outbound-rtp', time, {
          'kind': 'audio',
          'ssrc': 10,
          'bytesSent': bytes,
          'packetsSent': packets,
          'mediaSourceId': 'mic',
        }),
        if (source)
          rtc.StatsReport('mic', 'media-source', time, {
            'trackIdentifier': track,
            'totalSamplesDuration': duration,
            'totalAudioEnergy': energy,
          }),
        rtc.StatsReport('others', 'inbound-rtp', time, {
          'kind': 'audio',
          'bytesReceived': sec * 5000,
        }),
      ],
      trackId: 'input',
      hasPeers: peers,
      pulse: frames,
    );
  }

  test(
    'Windows: an active sender flatlines as last peer leaves, repairs once when a peer returns',
    () {
      tick(0, bytes: 1, packets: 1, frames: 10);
      tick(1, frames: 110);
      for (int i = 2; i <= 8; i++) {
        expect(tick(i, frames: 110, peers: false), isNull);
      }
      final signals = [
        for (int i = 9; i <= 18; i++) tick(i, frames: 110),
      ].nonNulls;
      expect(signals, [MicFlowIssue.capture]);
      expect(guard.reported, true);
      final epoch = guard.generation;
      tick(19, bytes: 48, packets: 4, frames: 205);
      expect(guard.reported, false);
      expect(guard.generation, isNot(epoch));
    },
  );
  test(
    'Android: local samples stop although published and receiver still moves',
    () {
      tick(0, duration: 0, packets: 1, bytes: 10);
      tick(1, duration: 1);
      final actions = [
        for (int i = 2; i <= 12; i++) tick(i, duration: 1),
      ].nonNulls;
      expect(actions, [MicFlowIssue.capture]);
    },
  );
  test(
    'data not advancing despite repeated live audio is a sender failure',
    () {
      final actions = [
        for (int i = 0; i < 10; i++)
          tick(i, duration: i.toDouble(), energy: i * .001),
      ].nonNulls;
      expect(actions, [MicFlowIssue.sender]);
    },
  );
  test('native voice callbacks work when statistics omit source energy', () {
    final actions = [
      for (int i = 0; i < 10; i++)
        tick(i, frames: (i << 32) + i * 100, source: false),
    ].nonNulls;
    expect(actions, [MicFlowIssue.sender]);
  });
  test(
    'limited reports require previous progress and a peer return before any repair',
    () {
      tick(0, bytes: 0, packets: 0, source: false);
      tick(1, source: false);
      for (int i = 2; i <= 11; i++) {
        expect(tick(i, source: false), isNull);
      }
      tick(12, peers: false, source: false);
      final actions = [
        for (int i = 13; i <= 28; i++) tick(i, source: false),
      ].nonNulls;
      expect(actions, [MicFlowIssue.noPackets]);
    },
  );
  test(
    'quiet active microphone, DTX, missing reports and no peers never trigger',
    () {
      for (int i = 0; i < 60; i++) {
        expect(
          tick(i, frames: i, duration: i.toDouble(), peers: i > 10),
          isNull,
        );
      }
      for (int i = 60; i < 120; i++) {
        expect(tick(i, packets: i), isNull);
        expect(guard.observe([], trackId: 'input', hasPeers: true), isNull);
      }
      for (int i = 120; i < 180; i++) {
        expect(
          tick(i, duration: i.toDouble(), energy: i * 0.03, peers: false),
          isNull,
        );
      }
    },
  );
  test('reordered, resumed, old track and recycled stats cannot trigger', () {
    for (final i in [0, 1, 2, 3, 3, 4, 5, 6, 10, 11, 12]) {
      expect(tick(i, duration: i.toDouble(), energy: i * .02), isNull);
    }
    for (int i = 13; i < 32; i++) {
      expect(
        tick(i, duration: i.toDouble(), energy: i * .02, track: 'previous'),
        isNull,
      );
    }
    for (int i = 32; i < 44; i++) {
      expect(tick(i, energy: i * .02, stream: 's${i ~/ 2}'), isNull);
    }
  });
}
