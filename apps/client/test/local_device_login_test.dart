import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/home/home_page.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Vault extends LoginVault {
  String? saved;
  @override
  Future<String?> read(String key) async => saved;
  @override
  Future<void> write(String key, String? value) async => saved = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const user = {'id': 'owner', 'nickname': '原房主'};
  const recovery = 'DLR-example-for-tests';
  late _Vault vault;
  late VoiceRoomController room;
  late TuoMengUpdateService updates;
  late List<http.Request> requests;
  late bool expired;
  late bool offline;
  late bool deviceEnabled;
  late bool renewalOffline;
  late bool revoked;

  setUp(() async {
    requests = [];
    vault = _Vault();
    expired = false;
    offline = false;
    deviceEnabled = true;
    renewalOffline = false;
    revoked = false;
    final bridge = FallbackPlatformBridge();
    final client = MockClient((request) async {
      requests.add(request);
      http.Response json(Object value) =>
          http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
      if (offline) throw const SocketException('offline');
      switch (request.url.path) {
        case '/api/v1/auth/options':
          return json({
            'service': 'tuomeng-server',
            'providers': [],
            'local': true,
            'deviceLogin': deviceEnabled,
          });
        case '/api/v1/auth/local':
        case '/api/v1/auth/recover':
          return json({'user': user, 'token': 'access'});
        case '/api/v1/auth/device':
          if (expired) return http.Response('{}', 401);
          return json({'deviceKey': 'test-device'});
        case '/api/v1/auth/recovery':
          return json({'recoveryCode': recovery});
        case '/api/v1/auth/renew':
          if (renewalOffline) throw const SocketException('offline');
          if (revoked) return http.Response('{}', 401);
          return json({'token': 'renewed', 'user': user});
        case '/api/v1/auth/profile':
          return json({
            'user': {'id': 'owner', 'nickname': '昵称'},
          });
        case '/api/v1/auth/logout':
          return json({'ok': true});
        case '/api/v1/spaces':
          if (expired && request.headers['authorization'] != 'Bearer renewed') {
            return http.Response('{}', 401);
          }
          return json({
            'user': user,
            'spaces': [
              {
                'id': 'space',
                'name': '原来的小队',
                'role': 'owner',
                'memberCount': 1,
              },
            ],
          });
      }
      return http.Response('{}', 404);
    });
    room = VoiceRoomController(
      platformBridge: bridge,
      profileStore: InMemoryProfileStore(),
      apiClient: TuoMengApiClient(httpClient: client),
      liveKitAdapter: RealLiveKitAdapter(),
    );
    updates = TuoMengUpdateService(
      bridge: bridge,
      isInActiveCall: () => false,
      httpClient: client,
    );
    await room.initialize();
    addTearDown(() async {
      updates.dispose();
      room.dispose();
      client.close();
      await bridge.dispose();
    });
  });

  Future<LobbyController> open() async {
    final lobby = LobbyController(
      room,
      vault: vault,
      packaged: 'https://voice.example.com',
    );
    addTearDown(lobby.dispose);
    await lobby.start();
    return lobby;
  }

  test(
    'an existing session enrolls on upgrade and resumes after expiry without creating a user',
    () async {
      vault.saved = jsonEncode({'nickname': '原房主', 'token': 'existing'});
      await open();
      expect(requests.last.url.path, '/api/v1/auth/device');
      expect(requests.last.headers['authorization'], 'Bearer existing');
      expect(jsonDecode(vault.saved!)['deviceKey'], 'test-device');
      expired = true;
      final next = await open();
      await next.refresh();
      expect(next.spaces.single.owner, isTrue);
      expect(requests.where((r) => r.url.path.endsWith('/local')), isEmpty);
      expect(
        requests.where((r) => r.url.path.endsWith('/device')),
        hasLength(1),
      );
      final renewal = requests.firstWhere((r) => r.url.path.endsWith('/renew'));
      expect(renewal.headers['authorization'], 'Bearer test-device');
      expect(jsonDecode(vault.saved!)['token'], 'renewed');
      expect(jsonDecode(vault.saved!)['deviceKey'], 'test-device');
      await next.rename('昵称');
      expect(next.savedName, '昵称');
      expect(jsonDecode(vault.saved!)['deviceKey'], 'test-device');
      offline = true;
      await next.logout();
      expect(vault.saved, isNotNull);
      expect(next.signedIn, isTrue);
      offline = false;
      await next.logout();
      expect(requests.last.headers['authorization'], 'Bearer test-device');
      expect(vault.saved, isNull);
    },
  );

  test(
    'new local sign-in enrolls only when supported and keeps the credential out of URLs',
    () async {
      deviceEnabled = false;
      final old = await open();
      await old.tryLocal('原房主');
      expect(old.signedIn, isTrue);
      expect(jsonDecode(vault.saved!).containsKey('deviceKey'), isFalse);
      await old.logout();
      deviceEnabled = true;
      final current = await open();
      await current.tryLocal('原房主');
      expect(current.signedIn, isTrue);
      expect(jsonDecode(vault.saved!)['deviceKey'], 'test-device');
      expect(await current.rotateRecovery(), recovery);
      expect(vault.saved, isNot(contains(recovery)));
      for (final request in requests) {
        expect(request.url.query, isEmpty);
      }
    },
  );

  test(
    'a network failure preserves the device until revocation is confirmed',
    () async {
      final lobby = await open();
      await lobby.tryLocal('原房主');
      final original = vault.saved;
      expired = true;
      renewalOffline = true;
      final restarted = await open();
      await restarted.refresh();
      expect(restarted.error, isNotNull);
      expect(restarted.savedName, '原房主');
      expect(vault.saved, original);
      renewalOffline = false;
      revoked = true;
      await restarted.refresh();
      expect(restarted.signedIn, isFalse);
      expect(restarted.savedName, isNull);
      expect(vault.saved, isNull);
      expect(
        requests.where((r) => r.url.path.endsWith('/local')),
        hasLength(1),
      );
    },
  );

  test(
    'an expired legacy session is never silently replaced with a new account',
    () async {
      vault.saved = jsonEncode({'nickname': '旧昵称', 'token': 'expired'});
      expired = true;
      final lobby = await open();
      expect(lobby.error, contains('同名会创建新账号'));
      expect(lobby.savedName, isNull);
      expect(lobby.signedIn, isFalse);
      expect(requests.where((r) => r.url.path.endsWith('/local')), isEmpty);
    },
  );

  testWidgets('recovery is masked and separate from a new nickname login', (
    tester,
  ) async {
    final lobby = await open();
    await tester.pumpWidget(
      MaterialApp(
        home: HomePage(controller: room, lobby: lobby, updateService: updates),
      ),
    );
    await tester.pumpAndSettle();
    final recover = find.byKey(const Key('recover_login'));
    await tester.ensureVisible(recover);
    await tester.pumpAndSettle();
    await tester.tap(recover);
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('recovery_code'));
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.enterText(field, recovery);
    await tester.tap(find.byKey(const Key('confirm_entry')));
    await tester.pumpAndSettle();
    expect(lobby.signedIn, isTrue);
    expect(lobby.spaces.single.owner, isTrue);
    expect(vault.saved, isNot(contains(recovery)));
    expect(requests.where((r) => r.url.path.endsWith('/local')), isEmpty);
    await tester.tap(find.byTooltip('个人资料'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('账号恢复码'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('生成恢复码'));
    await tester.pumpAndSettle();
    expect(find.text(recovery), findsOneWidget);
    await tester.tap(find.text('我已保存'));
    await tester.pumpAndSettle();
    expect(find.text(recovery), findsNothing);
  });
}
