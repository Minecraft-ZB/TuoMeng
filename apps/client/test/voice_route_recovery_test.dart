import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/voice_route_recovery.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  test(
    'real native 401 handshake renews once for concurrent media paths',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = _LoopbackHttp().createHttpClient(null);
      addTearDown(() async {
        client.close(force: true);
        await server.close(force: true);
      });
      var renewed = 0, denied = 0, accepted = 0;
      server.listen((req) async {
        if (req.headers.value(HttpHeaders.authorizationHeader) !=
            'Bearer fresh') {
          denied++;
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        accepted++;
        final socket = await WebSocketTransformer.upgrade(req);
        socket.listen((_) {});
        await socket.close();
      });
      var grant = 'expired';
      final ticket = VoiceTicket(() => grant, () async {
        renewed++;
        grant = 'fresh';
      });
      Future<void> dial(String token) async {
        final socket = await WebSocket.connect(
          'ws://${server.address.address}:${server.port}/voice',
          headers: {HttpHeaders.authorizationHeader: 'Bearer $token'},
          customClient: client,
        );
        await socket.drain<void>();
      }

      await Future.wait([ticket.connect(dial), ticket.connect(dial)]);
      expect([denied, renewed, accepted], [2, 1, 2]);
    },
  );
  test('explicit non-401 wins over incidental status text', () async {
    var renewals = 0;
    final ticket = VoiceTicket(() => 'current', () async {
      renewals++;
    });
    await expectLater(
      ticket.connect<void>((_) async {
        throw const WebSocketException('HTTP status code: 401', 403);
      }),
      throwsA(isA<WebSocketException>()),
    );
    expect(renewals, 0);
  });
  test(
    'the next media handshake uses the renewed seat, with a single shared retry',
    () async {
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
        if (value == 'second') {
          throw WebSocketException('HTTP status code: 401');
        }
        return value;
      }

      expect(await Future.wait([ticket.connect(open), ticket.connect(open)]), [
        'third',
        'third',
      ]);
      expect(renewals, 1);
      current = '';
      await expectLater(ticket.connect(open), throwsStateError);
    },
  );
  testWidgets(
    'two better connections required, poor or absent path never switches',
    (tester) async {
      var count = 0, slow = 0, calls = 0;
      final policy = DirectRecovery(
        () async => [null, 310, 26, 21][calls++],
        () => count++,
        () => slow++,
      );
      policy.fallback();
      policy.sample(320);
      await tester.pump(const Duration(seconds: 15));
      expect(slow, 1);
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 60));
      expect(count, 0);
      await tester.pump(const Duration(seconds: 5));
      expect(count, 1);
      policy.fallback();
      policy.sample(320);
      policy.stop();
      await tester.pump(const Duration(minutes: 3));
      expect(calls, 4);
    },
  );
}
