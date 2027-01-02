import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/platform/android_screen_share.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const bridge = MethodChannel('tuomeng/android_screen_share');
  final host =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final starts = <Map<Object?, Object?>>[];
  final closed = <int>[];
  Future<bool> start() =>
      AndroidScreenShare.start(width: 1280, height: 720, fps: 30);

  Future<void> stopped(int id) async {
    await host.handlePlatformMessage(
      bridge.name,
      bridge.codec.encodeMethodCall(MethodCall('stopped', id)),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    starts.clear();
    closed.clear();
    host.setMockMethodCallHandler(bridge, (call) async {
      if (call.method == 'supportsAudio') return true;
      final args = call.arguments as Map<Object?, Object?>;
      if (call.method == 'start') {
        starts.add(args);
        return true;
      }
      expect(call.method, 'stop');
      closed.add(args['id'] as int);
      return null;
    });
  });

  tearDown(() async {
    await AndroidScreenShare.stop();
    host.setMockMethodCallHandler(bridge, null);
  });

  test('one grant per share, ignore stale notification after rejoin', () async {
    var stops = 0;
    final sub = AndroidScreenShare.stopped.listen((_) => stops++);
    addTearDown(sub.cancel);
    expect(await start(), isTrue);
    expect(await start(), isFalse);
    expect(starts, hasLength(1));
    expect(starts.single['width'], 1280);
    expect(starts.single['height'], 720);
    expect(starts.single['fps'], 30);
    expect(starts.single['audio'], false);
    final first = starts.single['id'] as int;
    await AndroidScreenShare.stop();
    await AndroidScreenShare.stop();
    expect(closed, [first]);
    expect(await start(), isTrue);
    final second = starts.last['id'] as int;
    expect(first, isNot(second));
    await stopped(first);
    expect(stops, 0);
    await stopped(second);
    await stopped(second);
    expect(stops, 1);
    expect(await start(), isTrue);
  });

  test(
    'playback requires an explicit grant and ignores stale status',
    () async {
      final states = <String>[];
      final sub = AndroidScreenShare.audioStatus.listen(states.add);
      addTearDown(sub.cancel);
      Future<void> status(int id, String value) async {
        await host.handlePlatformMessage(
          bridge.name,
          bridge.codec.encodeMethodCall(
            MethodCall('audioStatus', {'id': id, 'status': value}),
          ),
          (_) {},
        );
        await Future<void>.delayed(Duration.zero);
      }

      expect(await AndroidScreenShare.supportsAudio, isTrue);
      expect(
        await AndroidScreenShare.start(
          width: 640,
          height: 360,
          fps: 10,
          audio: true,
        ),
        isTrue,
      );
      final id = starts.single['id'] as int;
      expect(starts.single['audio'], isTrue);
      await status(id, 'silent');
      await status(id, 'live');
      await status(id, 'unknown');
      await status(id, 'failed');
      await AndroidScreenShare.stop();
      await status(id, 'live');
      expect(await start(), isTrue);
      expect(starts.last['audio'], false);
      await status(id, 'failed');
      expect(states, ['silent', 'live', 'failed']);
    },
  );

  test('missing native playback support fails closed', () async {
    host.setMockMethodCallHandler(bridge, null);
    expect(await AndroidScreenShare.supportsAudio, isFalse);
  });

  test(
    'decline and cancellation cannot authorize a subsequent share',
    () async {
      final late = Completer<bool>();
      var issued = 0;
      host.setMockMethodCallHandler(bridge, (call) async {
        if (call.method == 'stop') return null;
        return switch (++issued) {
          1 => false,
          2 => await late.future,
          _ => true,
        };
      });
      expect(await start(), isFalse);
      final cancelled = start();
      await AndroidScreenShare.stop();
      expect(await start(), isTrue);
      late.complete(true);
      expect(await cancelled, isFalse);
      expect(await start(), isFalse);
    },
  );
}
