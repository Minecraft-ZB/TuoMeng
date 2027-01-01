import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:tuomeng/core/local_voice_activity.dart';
import 'package:tuomeng/core/remote_voice_activity.dart';

void main() {
  rtc.StatsReport sample(
    String id,
    Object level, {
    String kind = 'audio',
    String type = 'inbound-rtp',
  }) => rtc.StatsReport(id, type, 0, {
    'kind': kind,
    'trackIdentifier': id,
    'audioLevel': level,
  });
  test('only receiver levels with a matching track are used', () {
    final byTrack = <String, double>{};
    expect(
      receiverLevels(
        [
          sample('old', .9),
          sample('a', .9, type: 'media-source'),
          sample('a', .85, kind: 'video'),
          sample('a', 1.4),
          sample('a', 'NaN'),
          sample('a', .021),
          sample('a', .009),
          rtc.StatsReport('track', 'track', 0, {'trackIdentifier': 'b'}),
          rtc.StatsReport('voice', 'inbound-rtp', 0, {
            'mediaType': 'audio',
            'trackId': 'track',
            'audioLevel': '0.017',
          }),
        ],
        {'a': 'alice', 'b': 'bob'},
        byTrack: byTrack,
      ),
      {'alice': .021, 'bob': .017},
    );
    expect(byTrack, {'a': .021, 'b': .017});
  });

  testWidgets(
    'remote speaking responds within 48ms and recovers SDK fallback',
    (tester) async {
      var samples = [sample('a', 0), sample('b', .002)];
      var reads = 0;
      var changes = 0;
      final activity = RemoteVoiceActivity(
        read: () async {
          reads++;
          return samples;
        },
        onChanged: () => changes++,
      );
      activity.watch({'a': 'alice', 'b': 'bob'});
      await tester.pump(Duration.zero);
      expect(activity.speaking('alice'), isFalse);
      samples = [sample('a', .01), sample('b', 0)];
      await tester.pump(const Duration(milliseconds: 48));
      expect(activity.speaking('alice'), isTrue);
      expect(activity.speaking('bob'), isFalse);
      expect(changes, 2);
      expect(reads, 2);
      samples = [sample('a', 0), sample('b', 0)];
      await tester.pump(const Duration(milliseconds: 48));
      expect(activity.speaking('alice'), isTrue);
      samples = [];
      await tester.pump(const Duration(milliseconds: 48));
      expect(activity.speaking('alice'), isNull);
      activity.stop();
      final stopped = reads;
      await tester.pump(const Duration(seconds: 2));
      expect(reads, stopped);
    },
  );
  testWidgets(
    'late samples cannot cross channels or leak across track replacement',
    (tester) async {
      final first = Completer<List<rtc.StatsReport>>();
      int calls = 0;
      final samples = <Map<String, double>>[];
      final activity = RemoteVoiceActivity(
        read: () =>
            ++calls == 1 ? first.future : Future.value([sample('t', 0)]),
        onChanged: () {},
        onLevels: samples.add,
      );
      activity.watch({'t': 'alice'});
      await tester.pump(Duration.zero);
      activity.watch({'t': 'bob'});
      first.complete([sample('t', 1)]);
      await tester.pump(Duration.zero);
      expect(activity.speaking('alice'), isNull);
      expect(activity.speaking('bob'), isNot(isTrue));
      await tester.pump(const Duration(milliseconds: 48));
      expect(activity.speaking('bob'), isFalse);
      expect(samples, isNotEmpty);
      expect(samples.every((s) => s['t'] == 0), isTrue);
      activity.stop();
      expect(activity.speaking('bob'), isNull);
    },
  );

  testWidgets(
    'quiet local voice after steady low noise lights immediately and resets on mute',
    (tester) async {
      var level = .0015;
      double? meter;
      final local = LocalVoiceActivity(
        windows: false,
        readSender: () async => level,
        onLevel: (v) => meter = v,
        onChanged: () {},
      );
      local.request(true);
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 48));
        expect(local.speaking, isFalse);
      }
      level = .009;
      await tester.pump(const Duration(milliseconds: 48));
      expect(local.speaking, isTrue);
      expect(meter, .009);
      local.request(false);
      expect(local.speaking, isNull);
      expect(meter, 0);
    },
  );
}
