import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/member_latency.dart';
import 'package:tuomeng/core/models.dart';

List<int> _report(Object? ms, {String claimed = 'peer', int seq = 1}) =>
    utf8.encode(jsonEncode({'senderId': claimed, 'rttMs': ms, 'seq': seq}));

void main() {
  late MemberLatency latency;
  late int notifications;
  late List<List<int>> sent;

  setUp(() {
    notifications = 0;
    sent = [];
    latency = MemberLatency(
      publish: (bytes) async => sent.add(bytes),
      onChanged: () => notifications++,
    );
  });

  testWidgets('old clients, bad packets and expired reports stay unknown', (
    tester,
  ) async {
    for (final bytes in [
      _report(34, claimed: 'other'),
      _report(34, seq: 0),
      _report(true),
      _report('38'),
      _report(0),
      _report(-1),
      _report(60001),
      utf8.encode('{"senderId":"peer","seq":1}'),
      utf8.encode('{"senderId":"peer","seq":1,"rttMs":1e500}'),
      utf8.encode('{'),
      [255],
      List.filled(257, 0),
    ]) {
      latency.receive('peer', bytes);
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifications, 0);
    expect(latency.read('peer'), isNull);
    latency.receive('peer', _report(.6, seq: 2));
    latency.receive('b', _report(64, claimed: 'b'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(notifications, 1);
    expect(latency.read('peer'), .6);
    expect(latency.read('b'), 64);
    latency.receive('peer', _report(40));
    latency.receive('peer', _report(99, seq: 2));
    expect(latency.read('peer'), .6);
    latency.receive('b', _report(null, claimed: 'b', seq: 2));
    expect(latency.read('b'), isNull);
    await tester.pump(MemberLatency.lifetime);
    expect(latency.read('peer'), isNull);
    latency.clear();
  });

  testWidgets(
    'share only fresh readings with peers at most once per interval',
    (tester) async {
      latency.sample(
        'peer',
        const NetworkMetricsSnapshot(rttMs: 23),
        share: false,
      );
      expect(latency.read('peer'), 23);
      latency.sample(
        'peer',
        NetworkMetricsSnapshot(
          rttMs: 21,
          updatedAt: DateTime.now().subtract(const Duration(seconds: 15)),
        ),
        share: true,
      );
      for (final value in [0.0, -1.0, double.nan, double.infinity]) {
        latency.sample(
          'peer',
          NetworkMetricsSnapshot(rttMs: value),
          share: true,
        );
      }
      expect(sent, isEmpty);
      expect(latency.read('peer'), isNull);
      latency.sample(
        'peer',
        const NetworkMetricsSnapshot(rttMs: 6),
        share: true,
      );
      await tester.pump(const Duration(seconds: 1));
      latency.sample(
        'peer',
        const NetworkMetricsSnapshot(rttMs: 18),
        share: true,
      );
      expect(latency.read('peer'), 18);
      expect(jsonDecode(utf8.decode(sent.single)), {
        'senderId': 'peer',
        'seq': 1,
        'rttMs': 6.0,
      });
      await tester.pump(const Duration(seconds: 1));
      latency.sample('peer', const NetworkMetricsSnapshot(), share: true);
      expect(jsonDecode(utf8.decode(sent.last)), {
        'senderId': 'peer',
        'seq': 2,
        'rttMs': null,
      });
      expect(latency.read('peer'), isNull);
      await tester.pump(MemberLatency.interval);
      latency.sample('peer', const NetworkMetricsSnapshot(), share: true);
      expect(sent.length, 2);
      latency.sample(
        'peer',
        const NetworkMetricsSnapshot(rttMs: 9),
        share: true,
      );
      await tester.pump(MemberLatency.lifetime);
      expect(latency.read('peer'), isNull);
      latency.clear();
    },
  );

  testWidgets('one hung report cannot stall this call or replay old RTT', (
    tester,
  ) async {
    final first = Completer<void>();
    final second = Completer<void>();
    latency = MemberLatency(
      publish: (bytes) {
        sent.add(bytes);
        return switch (sent.length) {
          1 => first.future,
          2 => second.future,
          _ => Future.value(),
        };
      },
      onChanged: () {},
    );
    void sample(double ms) =>
        latency.sample('self', NetworkMetricsSnapshot(rttMs: ms), share: true);
    sample(50);
    await tester.pump(MemberLatency.interval);
    sample(48);
    expect(sent, hasLength(1));
    await tester.pump(MemberLatency.interval);
    sample(31);
    expect(sent, hasLength(2));
    expect(jsonDecode(utf8.decode(sent.last))['rttMs'], 31);
    await tester.pump(const Duration(seconds: 12));
    sample(49);
    expect(sent, hasLength(2));
    second.complete();
    await tester.pump();
    sample(27);
    expect(sent, hasLength(3));
    final peer = MemberLatency(publish: (_) async {}, onChanged: () {});
    peer.receive('self', sent.last);
    await tester.pump(const Duration(milliseconds: 300));
    first.complete();
    peer.receive('self', sent.first);
    expect(peer.read('self'), 27);
    peer.clear();
    latency.clear();
  });

  testWidgets(
    'a slow or failed publish never queues data or blocks a new call',
    (tester) async {
      final pending = Completer<void>();
      latency = MemberLatency(
        publish: (bytes) {
          sent.add(bytes);
          return pending.future;
        },
        onChanged: () => notifications++,
      );
      void sample() => latency.sample(
        'peer',
        const NetworkMetricsSnapshot(rttMs: 8),
        share: true,
      );
      sample();
      await tester.pump(MemberLatency.interval);
      sample();
      expect(sent, hasLength(1));
      latency.clear();
      expect(latency.read('peer'), isNull);
      sample();
      expect(sent, hasLength(2));
      pending.completeError(StateError('disconnected'));
      await tester.pump(MemberLatency.interval);
      sample();
      await tester.pump();
      expect(sent, hasLength(3));
      latency.clear();
      await tester.pump(MemberLatency.lifetime);
      expect(notifications, 0);
    },
  );
}
