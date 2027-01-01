import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/direct_network.dart';
import 'package:tuomeng/core/direct_voice.dart';

void main() {
  test('one lost first attempt is retried, authorization errors are not', () async {
    var attempts = 0;
    final result = await retryVoiceConnect(() async {
      if (++attempts == 1) throw const SocketException('lost');
      return 1;
    });
    expect(result, 1);
    expect(attempts, 2);
    await expectLater(retryVoiceConnect(() async {
      ++attempts;
      throw const WebSocketException('401');
    }), throwsA(isA<WebSocketException>()));
    expect(attempts, 3);
  });

  test('an unusable first interface cannot hide the healthy second route', () async {
    final options = [
      for (final i in [1, 2])
        (index:i,local:InternetAddress('192.168.1.$i'),gateway:InternetAddress('203.0.113.24')),
    ];
    final route = await chooseVoiceRoute(options, (option) async {
      if (option.index == 1) throw const SocketException('down');
      return true;
    });
    expect(route, options[1]);
    expect(await chooseVoiceRoute(options, (_) async => false), isNull);
    expect(await chooseVoiceRoute([options.first], (_) async => throw StateError('unnecessary')), options.first);
  });
  test(
    'WebSocket handshakes resolve default ports before either socket path',
    () async {
      final service = DirectNetwork(
        'https://app.example/dreamlink',
        '203.0.113.9',
      );
      for (final (url, port, direct) in [
        ('wss://app.example/dreamlink-signal/rtc', 443, true),
        ('wss://app.example:443/dreamlink-signal/rtc/v1', 443, true),
        ('wss://app.example:8443/dreamlink-signal/rtc', 8443, false),
        ('ws://localhost/rtc', 80, false),
        ('ws://localhost:7880/rtc', 7880, false),
      ]) {
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => client.close(force: true));
        Uri? seen;
        client.connectionFactory = (request, proxy, proxyPort) async {
          seen = effectiveHttpUri(request);
          throw const SocketException('test stops before opening a socket');
        };
        await expectLater(
          WebSocket.connect(url, customClient: client),
          throwsA(isA<SocketException>()),
        );
        expect(seen?.port, port, reason: url);
        expect(service.matches(seen!), direct, reason: url);
      }
      final raw = Uri.parse('https://app.example:0/dreamlink-signal/rtc?x=1');
      service.enabled.value = false;
      expect(service.matches(effectiveHttpUri(raw)), isFalse);
      expect(effectiveHttpUri(raw).port, 443);
      expect(effectiveHttpUri(raw).query, raw.query);
    },
  );

  test(
    'only the configured secure endpoint and its signaling path qualify',
    () {
      final network = DirectNetwork(
        'https://app.example/dreamlink/',
        '203.0.113.9',
      );
      expect(
        network.matches(
          Uri.parse('https://app.example/dreamlink/api/v1/auth/options'),
        ),
        isTrue,
      );
      expect(
        network.matches(
          Uri.parse('wss://app.example/dreamlink-signal/rtc?x=1'),
        ),
        isTrue,
      );
      for (final uri in [
        'https://app.example.evil/dreamlink',
        'https://app.example:9443/dreamlink',
        'https://app.example/a',
        'http://app.example/dreamlink',
        'wss://app.example/dreamlink-signal2',
        'https://a@app.example/dreamlink',
      ]) {
        expect(network.matches(Uri.parse(uri)), isFalse);
      }
      network.enabled.value = false;
      expect(
        network.matches(Uri.parse('https://app.example/dreamlink')),
        isFalse,
      );
    },
  );

  test(
    'ignore missing, internal, VPN-synthetic or malformed address hints',
    () {
      for (final hint in [
        '',
        'localhost',
        '::1',
        '127.0.0.1',
        '169.254.1.2',
        '192.168.1.7',
        '10.50.1.2',
        '172.16.10.10',
        '100.82.0.1',
        '198.18.0.123',
        '198.19.1.1',
        '224.0.0.1',
        '255.255.255.255',
      ]) {
        expect(publicGateway(hint), isNull);
      }
      expect(publicGateway('203.0.113.9'), isNotNull);
    },
  );

  final local = InternetAddress.loopbackIPv4;
  final gateway = InternetAddress('127.0.0.2');
  final route = (local: local, index: 1, gateway: gateway);
  test(
    'silent UDP triggers one secure stream, keeps packet boundaries and closes',
    () async {
      final sink = await RawDatagramSocket.bind(gateway, 7882);
      final peer = await RawDatagramSocket.bind(local, 0);
      final server = await HttpServer.bind(local, 0);
      final closed = Completer<void>();
      final opened = Completer<void>();
      var starts = 0;
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen(
          (data) {
            ws.add(data);
          },
          onDone: () {
            if (!closed.isCompleted) closed.complete();
          },
        );
      });
      final path = await VoiceDatagramPath.open(
        route,
        connect: () async {
          starts++;
          final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}');
          opened.complete();
          return ws;
        },
      );
      addTearDown(() async {
        path.close();
        peer.close();
        sink.close();
        await server.close(force: true);
      });
      final result = Completer<void>();
      final packets = <List<int>>[];
      peer.listen((event) {
        if (event != RawSocketEvent.read) return;
        packets.add(peer.receive()!.data);
        if (packets.length == 2) result.complete();
      });
      peer.send([2], local, path.port);
      await opened.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      peer.send([1, 2], local, path.port);
      peer.send([3], local, path.port);
      await result.future.timeout(const Duration(seconds: 3));
      expect(packets, [
        [1, 2],
        [3],
      ]);
      expect(starts, 1);
      path.close();
      await closed.future.timeout(const Duration(seconds: 3));
    },
    skip: !Platform.isLinux,
  );
  const candidate =
      'candidate:100 1 udp 2113994751 127.0.0.2 7882 typ host generation 0';

  test(
    'a refused compatibility stream releases the fallback without retry storms',
    () async {
      final sink = await RawDatagramSocket.bind(gateway, 7882);
      final peer = await RawDatagramSocket.bind(local, 0);
      var attempts = 0;
      final path = await VoiceDatagramPath.open(
        route,
        connect: () async {
          attempts++;
          throw const SocketException('compatibility service unavailable');
        },
      );
      final failed = Completer<void>();
      path.onUnavailable = () {
        if (!failed.isCompleted) failed.complete();
      };
      addTearDown(() {
        path.close();
        peer.close();
        sink.close();
      });
      peer.send([1], local, path.port);
      await failed.future.timeout(const Duration(seconds: 2));
      peer.send([2], local, path.port);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(attempts, 1);
    },
    skip: !Platform.isLinux,
  );

  test(
    'do not substitute TCP, TURN, arbitrary ports or non-service ICE targets',
    () {
      expect(isGatewayCandidate(candidate, route), isTrue);
      for (final bad in [
        '',
        'candidate:x',
        candidate.replaceFirst('udp', 'tcp'),
        candidate.replaceFirst('7882', '9999'),
        candidate.replaceFirst('host', 'relay'),
        candidate.replaceFirst('127.0.0.2', '127.0.0.3'),
      ]) {
        expect(isGatewayCandidate(bad, route), isFalse);
      }
    },
  );

  test(
    'loopback voice path pins both endpoints, returns opaque payload and closes',
    () async {
      final path = await VoiceDatagramPath.open(route);
      addTearDown(path.close);
      final normal = path.alternate(candidate);
      expect(normal, contains(' 127.0.0.1 ${path.port} typ host generation 0'));
      final service = await RawDatagramSocket.bind(gateway, 7882);
      final peer = await RawDatagramSocket.bind(local, 0);
      final wrong = await RawDatagramSocket.bind(gateway, 0);
      addTearDown(service.close);
      addTearDown(peer.close);
      addTearDown(wrong.close);
      final received = Completer<List<int>>();
      final packets = <List<int>>[];
      service.listen((e) {
        if (e != RawSocketEvent.read) return;
        final data = service.receive()!;
        packets.add(data.data);
        wrong.send([8], local, path.port);
        service.send([1, 5, 9], local, path.port);
      });
      peer.listen((e) {
        if (e != RawSocketEvent.read) return;
        final data = peer.receive()!;
        if (!received.isCompleted) received.complete(data.data);
      });
      peer.send([2, 4, 6], local, path.port);
      expect(await received.future.timeout(const Duration(seconds: 3)), [
        1,
        5,
        9,
      ]);
      expect(packets, [
        [2, 4, 6],
      ]);
      path.close();
      path.close();
      expect(path.closed, isTrue);
    },
    skip: !Platform.isLinux,
  );
}
