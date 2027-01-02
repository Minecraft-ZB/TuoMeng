import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/capture_diagnostics.dart';
import 'package:tuomeng/core/diagnostics.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/features/settings/diagnostic_settings.dart';

const _server = 'https://example.invalid/voice';
Future<Uri> _link() async => Uri.parse('$_server/api/v1/monitor');
typedef _Body = Map<String, Object?>;
List<Map> _events(_Body b) => (b['events'] as List).cast<Map>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Diagnostics log;
  late List<_Body> batches;

  Future<Map<String, dynamic>> sender(_Body body) async {
    batches.add(body);
    return {'ok': true, 'accepted': _events(body).length};
  }

  void bind({
    String user = 'alpha',
    bool monitor = false,
    DiagnosticUpload? upload,
  }) {
    log.bind(
      _server,
      user,
      upload ?? sender,
      monitor: monitor,
      monitorLink: _link,
    );
  }

  testWidgets(
    'capture reports before and after a roster change, then recovery; mute cancels sampling',
    (tester) async {
      var reads = 0;
      var repairs = 0;
      final reports = <Map<String, Object?>>[];
      final capture = CaptureDiagnostics(
        read: () async => {
          'active': 1,
          'muted': 0,
          'session': 4,
          'flags': 7,
          'inputDbfs': -18,
          'outputDbfs': -32,
          'validFrames': ++reads * 100,
          'recoveries': repairs,
          'delayMs': -1,
          'secret': 112,
        },
        emit: (kind, data, {String level = 'info'}) =>
            reports.add({...data, 'kind': kind, 'level': level}),
      );
      capture.observe(2);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      capture.observe(3);
      await tester.pump();
      expect(reports.map((s) => s['point']), [
        'start',
        'after',
        'before',
        'after',
      ]);
      expect(reports[2]['count'], 2);
      expect(reports.last['count'], 3);
      expect(reports.last['autoGain'], true);
      expect(reports.last.containsKey('echoDelayMs'), isFalse);
      expect(reports.last.containsKey('secret'), isFalse);
      repairs++;
      await tester.pump(const Duration(seconds: 1));
      expect(reports.last['kind'], 'audio.issue');
      expect(reports.last['level'], 'warn');
      expect(reports.last['point'], 'recovery');
      capture.observe(4);
      capture.observe(null);
      final stopped = reads;
      final size = reports.length;
      await tester.pump(const Duration(seconds: 15));
      expect(reports.length, size);
      expect(reads, stopped);
      capture.dispose();
    },
  );

  test(
    'audio diagnostic fields persist across queue upload without unlisted text',
    () async {
      bind();
      final values = {
        'point': 'recovery',
        'inputDbfs': -40,
        'outputDbfs': -60,
        'recoveries': 2,
        'recoveryReason': 3,
        'autoGain': true,
        'balance': true,
        'echoDelayMs': 280,
      };
      await log.settle();
      log.record('audio.issue', {...values, 'deviceName': 'never-send'});
      await log.flush();
      final row = _events(batches.last).last['data'] as Map;
      for (final value in values.entries) {
        expect(row[value.key], value.value);
      }
      expect(row.containsKey('deviceName'), isFalse);
    },
  );

  test('trace failures retain the stage but never the audio', () async {
    bind();
    await log.settle();
    const stages = ['verify', 'notification', 'capture', 'processing', 'network'];
    for (final stage in stages) {
      log.record('audio.issue', {
        'operation': 'upload',
        'category': 'microphone',
        'reason': stage,
        'phase': 'failed',
        'code': 'FORMAT',
        'count': 3,
        'audio': 'never-send',
      }, level: 'warn');
    }
    await log.flush();
    final rows = batches.expand(_events).map((e) => e['data'] as Map)
        .where((e) => e['operation'] == 'upload');
    expect(rows.map((r) => r['reason']), orderedEquals(stages));
    expect(rows.every((r) => !r.containsKey('audio')), isTrue);
  });

  Future<void> restart({String version = '0.3.9'}) async {
    log.dispose();
    await log.settle();
    log = await Diagnostics.forTesting(dir, version: version);
  }

  Future<List<File>> files() =>
      dir.list(recursive: true).where((e) => e is File).cast<File>().toList();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('tm-diag');
    log = await Diagnostics.forTesting(dir);
    batches = [];
  });
  tearDown(() async {
    log.dispose();
    await log.settle();
    await dir.delete(recursive: true);
  });

  test('journal and wire accept only typed fields and closed enums', () async {
    log.record('app.start', {'phase': 'start'});
    log.record('unknown.body', {'phase': 'start'});
    await log.flush();
    expect(batches, isEmpty);
    bind();
    log.record('voice.reconnect', {
      'phase': 'retry',
      'attempt': 2,
      'reason': 'notification',
      'delayMs': 123,
      'trace': 'abcdef0123456789',
      'code': 'SecretMessage',
      'rttMs': double.infinity,
      'durationMs': '112',
      'duration': true,
      'muted': 'true',
      'token': 'SecretToken',
      'body': 'SecretBody',
      'message': 'SecretMessage',
      'input': 'SecretDevice',
      'operation': 'SecretOperation',
      'output': 'Manual.Secret',
      'url': 'https://example.invalid/Secret',
      'bytes': 1e20,
    }, level: 'warn');
    await log.settle();
    await log.flush();
    await log.settle();
    final batch = batches.single;
    expect(
      batch.keys,
      unorderedEquals(['platform', 'device', 'version', 'events']),
    );
    expect(batch['device'], matches(RegExp(r'^[a-f0-9]{32}$')));
    expect((batch['device'] as String).substring(0, 8), log.device);
    expect(_events(batch).map((e) => e['kind']), [
      'app.start',
      'account.session',
      'voice.reconnect',
    ]);
    final item = _events(batch).last;
    expect(item['level'], 'warn');
    final data = item['data'] as Map;
    expect(data['trace'], 'abcdef0123456789');
    expect(data['reason'], 'notification');
    expect(
      data.keys,
      unorderedEquals([
        'seq',
        'uptimeMs',
        'phase',
        'attempt',
        'reason',
        'delayMs',
        'trace',
      ]),
    );
    final disk = (await files()).single.readAsStringSync();
    for (final value in [disk, jsonEncode(batches)]) {
      for (final s in ['Secret', 'example.invalid', 'alpha', 'Infinity']) {
        expect(value, isNot(contains(s)));
      }
    }
  });

  test(
    'failed batches survive restart without collisions or version skew',
    () async {
      bind(
        upload: (body) async {
          batches.add(body);
          throw const SocketException('offline');
        },
      );
      log.record('voice.gap', {'phase': 'start'}, level: 'error');
      await log.settle();
      await log.flush();
      expect(log.retrying, isTrue);
      final prior = batches.single;
      await restart(version: '0.3.10');
      bind();
      await log.settle();
      await log.flush();
      expect(batches.last, prior);
      await log.flush();
      expect(batches.last['version'], '0.3.10');
      expect(_events(batches.last), hasLength(1));
      await restart(version: '0.3.10');
      bind();
      await log.settle();
      await log.flush();
      expect(_events(batches.last), hasLength(1));
      expect(_events(batches.last).single['kind'], 'account.session');
      expect(log.retrying, isFalse);
    },
  );

  test(
    'an old acknowledgement cannot erase a new login or grant monitoring',
    () async {
      final reply = Completer<Map<String, dynamic>>();
      bind(upload: (body) => reply.future);
      log.record('audio.issue', {'reason': 'microphone'});
      await log.settle();
      final previous = log.flush();
      bind(user: 'bravo');
      log.record('app.update', {'phase': 'checking'});
      await log.settle();
      reply.complete({'ok': true, 'monitor': true});
      await previous;
      expect(log.monitor, isFalse);
      await log.flush();
      expect(_events(batches.single).map((e) => e['kind']), [
        'account.session',
        'app.update',
      ]);
      expect(jsonEncode(batches), isNot(contains('audio.issue')));
      expect(
        (await files()).single.readAsStringSync(),
        isNot(contains('audio.issue')),
      );
    },
  );

  test(
    'switch clears local buffer, persists, and allows authorized monitor access separately',
    () async {
      bind(monitor: true);
      await log.settle();
      expect(await files(), isNotEmpty);
      await log.setEnabled(false);
      await log.settle();
      expect(await files(), isEmpty);
      expect(await log.monitorUri(), await _link());
      log.record('voice.gap', {'phase': 'start'});
      await log.flush();
      expect(batches, isEmpty);
      await restart();
      expect(log.enabled, isFalse);
      bind();
      expect(await log.monitorUri(), isNull);
      await log.setEnabled(true);
      await log.settle();
      log.record('voice.state', {'phase': 'connected'});
      await log.flush();
      expect(_events(batches.single).map((e) => e['kind']), ['voice.state']);
    },
  );

  test(
    'rotation, bounded memory, ordering, batch size and deduplication',
    () async {
      bind();
      await log.settle();
      for (int i = 1; i <= 7600; i++) {
        log.record('voice.quality', {
          'rttMs': i,
          'sendKbps': 22,
          'lossPct': 0,
          'sampleMs': 1000,
          'route': 'udp',
          'recvKbps': 102,
          'jitterMs': 3,
        });
      }
      await log.settle();
      final journals = await files();
      expect(journals, hasLength(2));
      expect(journals.every((f) => f.lengthSync() <= 768 * 1024), isTrue);
      for (int i = 0; i < (3000 / 32).ceil(); i++) {
        await log.flush();
      }
      expect(
        batches.every(
          (b) =>
              _events(b).isNotEmpty &&
              _events(b).length <= 32 &&
              utf8.encode(jsonEncode(b)).length <= 96 * 1024,
        ),
        isTrue,
      );
      final all = batches.expand(_events);
      expect(all, hasLength(3000));
      expect(all.map((e) => e['id']).toSet(), hasLength(3000));
      expect(all.last['data']['rttMs'], 7600);
      expect(all.last['data']['skipped'], 1);
      await restart();
      bind();
      await log.settle();
      await log.flush();
      expect(_events(batches.last), hasLength(1));
    },
  );

  test(
    'API trace joins server and client without URL, bearer, content or recursive telemetry',
    () async {
      Diagnostics.instance = log;
      final seen = <http.Request>[];
      final api = TuoMengApiClient(
        httpClient: MockClient((r) async {
          seen.add(r);
          if (r.url.path.endsWith('/diagnostics')) {
            return http.Response(
              '{"ok":true,"monitor":true,"accepted":2}',
              200,
            );
          }
          if (r.url.path.endsWith('/monitor/code')) {
            return http.Response(jsonEncode({'code': 'a' * 32}), 200);
          }
          if (r.url.path.endsWith('/auth/local')) {
            throw const SocketException('Failed host lookup: privateAddress');
          }
          return http.Response(
            '{"error":{"code":"UNAUTHORIZED","message":"PrivateBody"}}',
            401,
          );
        }),
      );
      log.bind(
        _server,
        'alpha',
        (body) => api.uploadDiagnostics(_server, 'FakeSession', body),
        monitor: false,
        monitorLink: () => api.monitorLink(_server, 'FakeSession'),
      );
      await log.settle();
      await expectLater(
        api.lobby(
          _server,
          'spaces/Secret/channels/Private/messages',
          token: 'FakeSession',
          body: {'text': 'PrivateBody'},
        ),
        throwsA(isA<ApiException>()),
      );
      await expectLater(
        api.lobby(_server, 'auth/local', body: {'nickname': 'PrivateNickname'}),
        throwsA(isA<ApiException>()),
      );
      await log.flush();
      expect(log.monitor, isTrue);
      final link = await log.monitorUri();
      expect(link!.fragment, 'code=${'a' * 32}');
      await log.flush();
      expect(seen.length, 4);
      final request = seen[2];
      expect(request.url.path, '/voice/api/v1/diagnostics');
      expect(request.headers['Authorization'], 'Bearer FakeSession');
      expect(request.followRedirects, isFalse);
      final events = _events(jsonDecode(request.body) as _Body);
      expect(events, hasLength(3));
      final data = events[1]['data'] as Map;
      expect(data['operation'], 'spaces.messages');
      expect(data['trace'], seen.first.headers['X-TM-Trace']);
      expect(data['code'], 'UNAUTHORIZED');
      expect(data['status'], 401);
      expect(events.last['data']['code'], 'DNS');
      for (final s in [
        'Private',
        'FakeSession',
        'Secret',
        'privateAddress',
        'alpha',
        'Bearer',
      ]) {
        expect(request.body, isNot(contains(s)));
      }
    },
  );

  test(
    'TLS, offline, timeout and platform failures produce only stable categories',
    () {
      expect(Diagnostics.code(const HandshakeException('Private')), 'TLS');
      expect(Diagnostics.code(TimeoutException('Private')), 'TIMEOUT');
      expect(
        Diagnostics.code(const SocketException('Network is unreachable')),
        'OFFLINE',
      );
      expect(
        Diagnostics.code(PlatformException(code: 'permission_denied')),
        'PERMISSION',
      );
      expect(Diagnostics.code(Exception('Private')), 'UNKNOWN');
    },
  );

  test(
    'idle heartbeat is tied to the active login and stops on opt-out',
    () async {
      log.dispose();
      log = await Diagnostics.forTesting(
        dir,
        heartbeat: const Duration(milliseconds: 10),
      );
      log.lifecycle = 'hidden';
      bind();
      await log.settle();
      await Future<void>.delayed(const Duration(milliseconds: 45));
      await log.flush();
      final heartbeats = _events(
        batches.first,
      ).where((e) => e['kind'] == 'app.lifecycle');
      expect(heartbeats, isNotEmpty);
      expect(heartbeats.first['data']['background'], true);
      expect(heartbeats.first['data']['connected'], false);
      await log.setEnabled(false);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      await log.flush();
      expect(batches, hasLength(1));
    },
  );

  testWidgets(
    'compact mobile view shows device label and only the authorized entry',
    (tester) async {
      tester.view.physicalSize = const Size(330, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: DiagnosticSettings(log),
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining(log.device), findsOneWidget);
      expect(find.text('运行监控'), findsNothing);
      await tester.runAsync(() async {
        bind(monitor: true);
        await log.settle();
      });
      await tester.pump();
      expect(find.text('运行监控'), findsOneWidget);
      await tester.runAsync(() async {
        log.unbind();
        await log.settle();
      });
      await tester.pump();
      expect(find.text('运行监控'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
