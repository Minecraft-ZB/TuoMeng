import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/direct_network.dart';

void main() {
  const endpoint = 'https://chat.example/dreamlink';
  const signal = 'wss://chat.example/dreamlink-signal/rtc';
  const wifi = {
    'mode': 'physical',
    'local': '192.168.2.15',
    'gateway': '203.0.113.24',
  };

  test('only explicit voice joins refresh the physical network', () {
    final network = DirectNetwork('$endpoint/', '');
    for (final path in ['rooms', 'rooms/join', 'spaces/test/voice']) {
      final uri = Uri.parse('$endpoint/api/v1/$path');
      expect(network.isVoiceAdmission('POST', uri), isTrue);
      expect(network.isVoiceAdmission('GET', uri), isFalse);
      expect(
        network.isVoiceAdmission('POST', uri.replace(host: 'other.example')),
        isFalse,
      );
      expect(
        network.isVoiceAdmission('POST', uri.replace(port: 8443)),
        isFalse,
      );
    }
    for (final path in [
      'rooms/r/leave',
      'sessions/renew',
      'spaces/test/channels/voice',
      'spaces/create',
    ]) {
      expect(
        network.isVoiceAdmission('POST', Uri.parse('$endpoint/api/v1/$path')),
        isFalse,
      );
    }
  });

  test(
    'only a confirmed current network can contribute a voice path',
    () async {
      final network = DirectNetwork(endpoint, '');
      expect(await network.forVoice(signal), isNull);
      network.applyAndroidReport(wifi);
      expect(network.androidStatus.value, AndroidRouteStatus.physical);
      expect((await network.forVoice(signal))?.local.address, wifi['local']);
      expect(
        (await network.forVoice(signal))?.gateway.address,
        wifi['gateway'],
      );
      expect(
        await network.forVoice('wss://other.example/dreamlink-signal'),
        isNull,
      );
      for (final mode in ['system', 'fallback', 'checking', 'unknown']) {
        network.applyAndroidReport({...wifi, 'mode': mode});
        expect(await network.forVoice(signal), isNull);
        network.applyAndroidReport(wifi);
      }
      for (final report in [
        {...wifi, 'gateway': '198.18.0.1'},
        {...wifi, 'local': '127.0.0.1'},
        {...wifi, 'local': '::1'},
        {'mode': 'physical'},
        null,
      ]) {
        network.applyAndroidReport(report);
        expect(await network.forVoice(signal), isNull);
      }
      network.applyAndroidReport({...wifi, 'local': '192.168.3.5'});
      expect((await network.forVoice(signal))?.local.address, '192.168.3.5');
      await network.change(false);
      network.applyAndroidReport(wifi);
      expect(await network.forVoice(signal), isNull);
      expect(network.androidStatus.value, AndroidRouteStatus.system);
    },
  );

  test(
    'network switch retires idle sockets but finishes ongoing requests',
    () async {
      final network = DirectNetwork(endpoint, '')..applyAndroidReport(wifi);
      final client = AndroidServiceClient(network);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final waiting = Completer<void>();
      final resume = Completer<void>();
      final ports = <int>[];
      final requests = <String>[];
      addTearDown(() async {
        if (!resume.isCompleted) resume.complete();
        client.close();
        await server.close(force: true);
      });
      server.listen((r) async {
        ports.add(r.connectionInfo!.remotePort);
        requests.add(r.uri.path);
        if (r.uri.path == '/file') {
          waiting.complete();
          await resume.future;
        }
        r.response.write('ok');
        await r.response.close();
      });
      final download = client.get(uri.resolve('/file'));
      await waiting.future.timeout(const Duration(seconds: 3));
      await client.get(uri.resolve('/list'));
      await client.get(uri.resolve('/cached'));
      expect(ports[1], ports[2]);
      network.applyAndroidReport({'mode': 'system'});
      expect((await client.post(uri.resolve('/voice'))).body, 'ok');
      expect(ports.last, isNot(ports[2]));
      resume.complete();
      expect((await download).body, 'ok');
      expect(requests, ['/file', '/list', '/cached', '/voice']);
    },
  );
}
