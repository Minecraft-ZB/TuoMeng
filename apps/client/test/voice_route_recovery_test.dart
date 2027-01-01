import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/voice_route_recovery.dart';

void main() {
  test('the next media handshake uses the renewed seat, with a single shared retry', () async {
    var current = 'first';
    var renewals = 0;
    final ticket = VoiceTicket(() => current, () async {
      renewals++;
      await Future<void>.delayed(Duration.zero);
      current = 'third';
    });
    current = 'second';
    Future<String> open(String value) async {
      expect(value, isNot('first'));
      if (value == 'second') throw WebSocketException('HTTP status code: 401');
      return value;
    }
    expect(await Future.wait([ticket.connect(open),ticket.connect(open)]),
        ['third','third']);
    expect(renewals,1);
    current = '';
    await expectLater(ticket.connect(open), throwsStateError);
  });
  testWidgets('two better connections required, poor or absent path never switches', (tester) async {
    var count=0, slow=0, calls=0;
    final policy=DirectRecovery(() async => [null, 310, 26, 21][calls++],
        () => count++, () => slow++);
    policy.fallback();
    policy.sample(320);
    await tester.pump(const Duration(seconds:15));
    expect(slow,1);
    await tester.pump(const Duration(seconds:30));
    await tester.pump(const Duration(seconds:60));
    expect(count,0);
    await tester.pump(const Duration(seconds:5));
    expect(count,1);
    policy.fallback();
    policy.sample(320);
    policy.stop();
    await tester.pump(const Duration(minutes:3));
    expect(calls,4);
  });
}
