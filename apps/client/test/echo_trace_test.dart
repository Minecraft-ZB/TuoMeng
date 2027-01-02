import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/echo_trace.dart';

void main() {
  testWidgets('stop on mute and never send a late result to another room', (
    tester,
  ) async {
    final session = ValueNotifier<String?>(null);
    final control = <int>[];
    final posts = <Map<String, Object?>>[];
    final pending = Completer<Object?>();
    // The Windows engine uses unmodifiable views for large native replies.
    final bytes = (Uint8List(24000)..[42] = 115).asUnmodifiableView();
    final log = <Map<String, Object?>>[];
    var read = 0;
    final pump = EchoTracePump(
      session,
      () => session.value,
      (body) async {
        posts.add(body);
        return body['op'] == 'start' ? {'id': 'abcd' * 6} : {'ok': true};
      },
      () => 3,
      emit: (kind, fields, {level = 'info'}) => log.add(fields),
      control: (cmd) async {
        control.add(cmd);
        return true;
      },
      take: () async {
        if (read++ > 0) return pending.future;
        return {
          'age': 1000,
          'seq': 1,
          'capture': 42,
          'render': 12,
          'delay': 512,
          'margin': 20,
          'gain': 100,
          'audio': bytes,
          'flags': Uint8List(100),
        };
      },
    );
    expect(posts, isEmpty);
    session.value = 'first';
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 410));
    expect(posts.last['members'], 3);
    expect(bytes[42], 115);
    expect(log.single['phase'], 'success');
    expect(log.single.containsKey('audio'), isFalse);
    expect((posts.last['audio']! as String).length, 32000);
    await tester.pump(const Duration(milliseconds: 410));
    session.value = null;
    expect(control, [1, 0]);
    expect(posts.last['op'], 'stop');
    session.value = 'second';
    pending.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 410));
    expect(control, [1, 0, 1]);
    expect(posts.where((p) => p['op'] == 'chunk'), hasLength(1));
    pump.dispose();
    expect(control.last, 0);
    session.dispose();
  });

  testWidgets(
    'read-only data and rejected upload leave a sanitized failure and stop capture',
    (tester) async {
      final session = ValueNotifier<String?>('session');
      final reports = <Map<String, Object?>>[];
      final states = <int>[];
      final pump = EchoTracePump(
        session,
        () => session.value,
        (body) async =>
            body['op'] == 'start' ? {'id': '1234' * 6} : {'ok': false},
        () => 2,
        emit: (kind, fields, {level = 'info'}) => reports.add(fields),
        control: (cmd) async {
          states.add(cmd);
          return true;
        },
        take: () async => {
          'seq': 1,
          'age': 1030,
          'capture': 1,
          'render': 8,
          'delay': 616,
          'margin': 20,
          'gain': 100,
          'audio': Uint8List(24000).asUnmodifiableView(),
          'flags': Uint8List(100).asUnmodifiableView(),
        },
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 410));
      expect(states, [1, 0]);
      expect(reports.single['phase'], 'failed');
      expect(reports.single['reason'], 'network');
      expect(reports.single['operation'], 'upload');
      expect(
        reports.single.keys,
        unorderedEquals([
          'category',
          'operation',
          'phase',
          'reason',
          'count',
          'code',
        ]),
      );
      pump.dispose();
      session.dispose();
    },
  );

  testWidgets('failed operator check never starts a tap', (tester) async {
    final source = ValueNotifier('member');
    var calls = 0;
    final pump = EchoTracePump(
      source,
      () => source.value,
      (_) async => {},
      () => 2,
      control: (cmd) async {
        calls++;
        return true;
      },
    );
    await tester.pump();
    expect(calls, 0);
    pump.dispose();
    source.dispose();
  });

  testWidgets('late authorization cannot arm a muted sender', (tester) async {
    final session = ValueNotifier<String?>('call');
    final response = Completer<Map<String, dynamic>>();
    var calls = 0;
    final pump = EchoTracePump(
      session,
      () => session.value,
      (_) => response.future,
      () => 1,
      control: (cmd) async {
        calls++;
        return true;
      },
    );
    session.value = null;
    response.complete({'id': 'abcd' * 6});
    await tester.pump();
    expect(calls, 0);
    pump.dispose();
    session.dispose();
  });
}
