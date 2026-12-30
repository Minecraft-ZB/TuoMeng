import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:tuomeng/core/local_voice_activity.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const audio = MethodChannel('tuomeng/windows_audio');
  tearDown(() => messenger.setMockMethodCallHandler(audio, null));

  test('only a matching local audio source can light the avatar', () {
    rtc.StatsReport sample(
      String kind,
      String id,
      Object level, {
      String type = 'media-source',
    }) => rtc.StatsReport(id, type, 0, {
      'kind': kind,
      'trackIdentifier': id,
      'audioLevel': level,
    });
    final unrelated = [
      sample('video', 'mic', 1),
      sample('audio', 'mic', 1, type: 'inbound-rtp'),
      sample('audio', 'previous', 1),
      sample('audio', 'mic', 'NaN'),
      sample('audio', 'mic', 1.2),
    ];
    expect(microphoneLevel(unrelated, 'mic'), isNull);
    expect(
      microphoneLevel([...unrelated, sample('audio', 'mic', 0.1)], 'mic'),
      .1,
    );
  });

  testWidgets(
    'Windows renders a local attack on the first 40ms reading and holds across brief silence',
    (tester) async {
      var volume = 1420;
      final enabled = <bool>[];
      var samples = 0;
      messenger.setMockMethodCallHandler(audio, (call) async {
        if (call.method == 'enableMicrophoneActivity') {
          enabled.add(call.arguments as bool);
          return true;
        }
        if (call.method != 'takeMicrophoneActivity') {
          throw MissingPluginException();
        }
        samples++;
        return volume;
      });
      int changes = 0;
      final meter = LocalVoiceActivity(
        windows: true,
        readSender: () async => fail('unexpected RTC polling'),
        onChanged: () => changes++,
      );
      expect(enabled, isEmpty);
      meter.request(true);
      await tester.pump(Duration.zero);
      expect(enabled, [true]);
      await tester.pump(const Duration(milliseconds: 40));
      expect(samples, 1);
      await tester.pump(Duration.zero);
      expect(meter.speaking, isTrue);
      expect(changes, 1);
      volume = 0;
      await tester.pump(const Duration(milliseconds: 120));
      expect(meter.speaking, isTrue);
      await tester.pump(const Duration(milliseconds: 60));
      expect(meter.speaking, isFalse);
      expect(changes, 2);
      meter.request(false);
      final prior = samples;
      await tester.pump(const Duration(seconds: 1));
      expect(samples, prior);
      expect(enabled, [true, false]);
    },
  );

  testWidgets('late input stats cannot illuminate after muting or rejoining', (
    tester,
  ) async {
    final first = Completer<double?>();
    var samples = 0;
    final meter = LocalVoiceActivity(
      windows: false,
      readSender: () => ++samples == 1 ? first.future : Future.value(0),
      onChanged: () {},
    );
    meter.request(true);
    await tester.pump(const Duration(milliseconds: 85));
    meter.request(false);
    meter.request(true);
    first.complete(1);
    await tester.pump();
    expect(meter.speaking, isNull);
    await tester.pump(const Duration(milliseconds: 85));
    expect(meter.speaking, isFalse);
    meter.request(false);
    await tester.pump(const Duration(seconds: 1));
    expect(samples, 2);
  });
}
