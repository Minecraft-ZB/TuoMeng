import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/platform/playback_suppression.dart';

void main() {
  const channel = MethodChannel('tuomeng/windows_audio');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const matched = {
    'state': 'matched',
    'mode': 'bluetooth',
    'delayMs': 294,
    'reductionDb': 14,
  };

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets('stale device measurements never survive a mode switch or mute', (
    tester,
  ) async {
    final pending = Completer<Map<String, Object>>();
    final second = Completer<Map<String, Object>>();
    final requests = <String>[];
    var queried = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'playbackSuppressionInfo') {
        queried += 1;
        return queried == 1 ? pending.future : second.future;
      }
      requests.add(
        call.arguments['enabled'] == true
            ? call.arguments['mode'] as String
            : 'off',
      );
      return true;
    });
    final monitor = WindowsPlaybackSuppression();
    monitor.request(true, outputDeviceId: 'out-b');
    await tester.pump();
    expect(requests, ['auto']);
    expect(queried, 1);
    monitor.request(true, outputDeviceId: 'out-b', mode: PlaybackMode.speaker);
    await tester.pump();
    expect(queried, 2);
    pending.complete(matched);
    await tester.pump();
    expect(monitor.value.state, PlaybackState.starting);
    expect(monitor.value.delayMs, isNull);
    monitor.request(false);
    second.complete({...matched, 'mode': 'speaker'});
    await tester.pump(const Duration(seconds: 3));
    expect(requests, ['auto', 'speaker', 'off']);
    expect(queried, 2);
    expect(monitor.value.state, PlaybackState.off);
    expect(monitor.value.reductionDb, isNull);
    monitor.dispose();
  });

  testWidgets('readings require an acoustic match on an active speaker', (
    tester,
  ) async {
    final monitor = WindowsPlaybackSuppression();
    var data = <String, Object>{...matched};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setPlaybackSuppression') return true;
      return data;
    });
    monitor.request(true, outputDeviceId: 'out-b');
    await tester.pump();
    expect(monitor.value.mode, PlaybackMode.bluetooth);
    expect(monitor.value.delayMs, 294);
    expect(monitor.value.reductionDb, 14);
    Future<void> sample(Map<String, Object> fields) async {
      data = {...matched, ...fields};
      await tester.pump(const Duration(milliseconds: 260));
    }

    data = {...matched, 'state': 'doubleTalk', 'reductionDb': 0};
    monitor.addListener(() {});
    await tester.pump(Duration.zero);
    expect(monitor.value.state, PlaybackState.doubleTalk);
    expect(monitor.value.reductionDb, 0);
    await sample({'state': 'matched', 'reductionDb': -1, 'delayMs': -1});
    expect(monitor.value.delayMs, isNull);
    expect(monitor.value.reductionDb, isNull);
    for (final state in ['waiting', 'learning', 'ready', 'unavailable']) {
      await sample({'state': state});
      expect(
        monitor.value.state.name,
        state == 'ready' ? 'unavailable' : state,
      );
      expect(monitor.value.delayMs, isNull);
      expect(monitor.value.reductionDb, isNull);
    }
    await sample({'state': 'matched', 'mode': 'headphones'});
    expect(monitor.value.state, PlaybackState.unavailable);
    expect(monitor.value.delayMs, isNull);
    await sample({'state': 'headphones', 'mode': 'headphones'});
    expect(monitor.value.state, PlaybackState.headphones);
    expect(monitor.value.reductionDb, isNull);
    monitor.dispose();
    await tester.pump();
  });
}
