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

  test('a validated default route can provide 443 fallback without a VPN', () async {
    final network = DirectNetwork('https://chat.example/team', '203.0.113.24',
        resolve: (_) async => [InternetAddress('198.18.0.1')]);
    const url = 'wss://chat.example/team-signal/rtc';
    network.applyAndroidReport({'mode':'system', 'systemLocal':wifi['local']});
    final route = await network.forVoice(url);
    expect(route?.local.address, wifi['local']);
    expect(route?.gateway.address, wifi['gateway']);
    expect(await network.forVoice(signal), isNull);
    for (final status in ['checking','fallback','unknown']) {
      network.applyAndroidReport({'mode':status, 'systemLocal':wifi['local']});
      expect(await network.forVoice(url), isNull);
    }
    network.enabled.value = false;
    network.applyAndroidReport({'mode':'system', 'systemLocal':wifi['local']});
    expect(await network.forVoice(url), isNull);
  });

  test('runtime DNS takes priority over a stale build-machine hint', () async {
    final network = DirectNetwork(endpoint, '203.0.113.24',
      resolve: (name) async {
        expect(name, 'chat.example');
        return [InternetAddress('198.18.0.1'), InternetAddress('203.0.113.42')];
      });
    network.applyAndroidReport({'mode':'system', 'systemLocal':wifi['local']});
    expect((await network.forVoice(signal))?.gateway.address, '203.0.113.42');
  });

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

  test('synthetic VPN DNS learns the HTTPS address once and keeps it on rejoin', () async {
    final targets = <Uri>[];
    final network = DirectNetwork(endpoint, '',
      resolve: (_) async => [InternetAddress('198.18.0.3')],
      routeRequest: (target) async {
        targets.add(target);
        return '203.0.113.29';
      });
    network.applyAndroidReport({'mode': 'system', 'systemLocal': wifi['local']});
    expect(await network.forVoice('wss://other.example/dreamlink-signal'), isNull);
    expect(targets, isEmpty);
    expect((await network.forVoice(signal))?.gateway.address, '203.0.113.29');
    await network.prepareRequest('POST', Uri.parse('$endpoint/api/v1/spaces/team/voice'));
    network.applyAndroidReport({...wifi, 'gateway': '198.18.3.6', 'local': '192.168.4.7'});
    final second = await network.forVoice(signal);
    expect(second?.local.address, '192.168.4.7');
    expect(second?.gateway.address, '203.0.113.29');
    expect(targets, [Uri.parse('$endpoint/api/v1/auth/options')]);
    network.enabled.value = false;
    expect(await network.forVoice(signal), isNull);
  });

  test('invalid route headers are ignored and existing direct deployments stay independent', () async {
    for (final answer in ['127.0.0.1', '192.168.3.2', '198.18.1.1', 'bad', null]) {
      final network = DirectNetwork(endpoint, '', resolve: (_) async => [],
          routeRequest: (_) async => answer);
      network.applyAndroidReport({'mode': 'system', 'systemLocal': wifi['local']});
      expect(await network.forVoice(signal), isNull);
    }
    var calls = 0;
    final pinned = DirectNetwork(endpoint, '203.0.113.238', resolve: (_) async => [],
        routeRequest: (_) async { calls++; return null; });
    pinned.applyAndroidReport({'mode': 'system', 'systemLocal': wifi['local']});
    expect((await pinned.forVoice(signal))?.gateway.address, '203.0.113.238');
    expect(calls, 0);
  });

  test('a late DNS reply cannot replace a new active network during join', () async {
    final first = Completer<List<InternetAddress>>();
    var attempts = 0;
    final network = DirectNetwork(endpoint, '', resolve: (_) {
      if (++attempts == 1) return first.future;
      return Future.value([InternetAddress('203.0.113.144')]);
    });
    network.applyAndroidReport({'mode': 'system', 'systemLocal': '192.168.2.15'});
    final pending = network.forVoice(signal);
    network.applyAndroidReport({'mode': 'system', 'systemLocal': '192.168.3.8'});
    final current = await network.forVoice(signal);
    first.complete([InternetAddress('203.0.113.12')]);
    expect((await pending)?.local.address, '192.168.3.8');
    expect(current?.gateway.address, '203.0.113.144');
    expect((await network.forVoice(signal))?.gateway.address, '203.0.113.144');
    expect(attempts, 2);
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
