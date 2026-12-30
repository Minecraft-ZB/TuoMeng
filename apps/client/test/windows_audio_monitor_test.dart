import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/platform/windows_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuomeng/windows_audio');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const tick = Duration(seconds: 1);
  const initial = {'input': 'usb-mic', 'output': 'headphones'};
  const changed = {'input': 'usb-mic', 'output': 'speaker'};
  late WindowsAudioMonitor monitor;
  late int changes;
  late List<MethodCall> calls;
  late Map<String, String>? defaults;
  late bool fail;
  Completer<Map<String, String>>? pending;

  setUp(() {
    changes = 0;
    calls = [];
    pending = null;
    defaults = initial;
    fail = false;
    monitor = WindowsAudioMonitor(() => changes++, interval: tick);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (fail) throw PlatformException(code: 'device_unavailable');
      if (call.method == 'readDefaults') {
        if (pending != null) return pending!.future;
        return defaults;
      }
      if (call.method == 'setMicrophoneGain') return true;
      throw MissingPluginException();
    });
  });
  tearDown(() {
    monitor.watch(false);
    messenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('poll only while watching and notify once per endpoint change', (
    tester,
  ) async {
    await tester.pump(tick);
    expect(calls, isEmpty);
    expect(await monitor.refresh(), (input: 'usb-mic', output: 'headphones'));
    monitor.watch(true);
    monitor.watch(true);
    await tester.pump(tick);
    expect(calls, hasLength(2));
    expect(changes, 0);

    defaults = changed;
    await tester.pump(tick);
    await tester.pump(tick);
    expect(changes, 1);
    defaults = {'input': 'webcam', 'output': 'speaker'};
    await tester.pump(tick);
    expect(changes, 2);

    monitor.watch(false);
    monitor.watch(false);
    final count = calls.length;
    defaults = initial;
    await tester.pump(tick * 3);
    expect(calls, hasLength(count));
    monitor.watch(true);
    await tester.pump(tick);
    expect(changes, 3);
    monitor.watch(false);
    expect(calls.every((call) => call.method == 'readDefaults'), isTrue);
  });

  testWidgets('stopped watcher drops late replies and never overlaps reads', (
    tester,
  ) async {
    await monitor.refresh();
    pending = Completer<Map<String, String>>();
    monitor.watch(true);
    await tester.pump(tick);
    await tester.pump(tick * 4);
    expect(calls, hasLength(2));
    monitor.watch(false);
    monitor.watch(true);
    pending!.complete(changed);
    await tester.pump();
    expect(changes, 0);
    pending = null;
    defaults = changed;
    await tester.pump(tick);
    expect(changes, 1);
    monitor.watch(false);
  });

  testWidgets(
    'refresh shares reads and retains the last complete pair after failures',
    (tester) async {
      fail = true;
      expect(await monitor.refresh(), isNull);
      fail = false;
      pending = Completer<Map<String, String>>();
      final first = monitor.refresh();
      final second = monitor.refresh();
      await tester.pump();
      expect(calls, hasLength(2));
      pending!.complete(initial);
      final saved = await first;
      expect(saved, (input: 'usb-mic', output: 'headphones'));
      expect(await second, saved);
      pending = null;
      fail = true;
      expect(await monitor.refresh(), saved);
      monitor.watch(true);
      await tester.pump(tick);
      fail = false;
      defaults = {'input': 'another'};
      expect(await monitor.refresh(), saved);
      defaults = null;
      await tester.pump(tick);
      expect(await monitor.refresh(), saved);
      expect(changes, 0);
      defaults = changed;
      await tester.pump(tick);
      expect(changes, 1);
      monitor.watch(false);
    },
  );

  test(
    'gain is clamped without reading devices and native failures are explicit',
    () async {
      for (final value in [-20, 0, 96, 100, 150, 200, 225]) {
        expect(await monitor.setGain(value), isTrue);
      }
      expect(calls.map((call) => call.arguments), [
        0,
        0,
        96,
        100,
        150,
        200,
        200,
      ]);
      expect(calls.every((call) => call.method == 'setMicrophoneGain'), isTrue);
      fail = true;
      expect(await monitor.setGain(100), isFalse);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await monitor.setGain(100), isFalse);
    },
  );
}
