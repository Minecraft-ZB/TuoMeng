import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/diagnostics.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/home/home_page.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Vault extends LoginVault {
  String? saved;
  bool failWrite = false;
  @override
  Future<String?> read(String key) async => saved;
  @override
  Future<void> write(String key, String? value) async {
    if (failWrite) throw const FileSystemException('unavailable');
    saved = value;
  }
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
  late bool distinct;
  late bool mismatch;
  late bool hasSpace;
  Completer<void>? freezeMobile;

  setUp(() async {
    requests = [];
    vault = _Vault();
    expired = false;
    offline = false;
    deviceEnabled = true;
    renewalOffline = false;
    revoked = false;
    distinct = false;
    mismatch = false;
    hasSpace = false;
    freezeMobile = null;
    final bridge = FallbackPlatformBridge();
    final client = MockClient((request) async {
      requests.add(request);
      http.Response json(Object value) =>
          http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
      if (offline) throw const SocketException('offline');
      if (distinct) {
        const phone = {'id': 'u_test_00112233', 'nickname': '同名'};
        const pc = {'id': 'u_test_44556677', 'nickname': '同名'};
        final auth = request.headers['authorization'];
        final desktop = auth == 'Bearer pc-token' || auth == 'Bearer pc-next';
        const first = <String, Object>{
          'id': 'original', 'name': '桌面小队', 'role': 'owner', 'memberCount': 2,
        };
        switch (request.url.path) {
          case '/api/v1/auth/local':
            return json({'user': phone, 'token': 'phone-token'});
          case '/api/v1/auth/recover':
            if (jsonDecode(request.body)['recoveryCode'] != recovery) {
              return http.Response('{}', 401);
            }
            return json({'user': pc, 'token': 'pc-token'});
          case '/api/v1/auth/device':
            return json({'deviceKey': desktop ? 'pc-key' : 'phone-key'});
          case '/api/v1/auth/renew':
            if (auth == 'Bearer pc-key') return json({'user': pc, 'token': 'pc-next'});
            if (auth == 'Bearer phone-key') return json({'user': phone, 'token': 'phone-next'});
            return http.Response('{}', 401);
          case '/api/v1/spaces':
            if (expired && !auth!.endsWith('-next')) return http.Response('{}', 401);
            if (!desktop) await freezeMobile?.future;
            return json({
              'user': desktop && !mismatch ? pc : phone,
              'spaces': [if (desktop || hasSpace) first],
            });
        }
      }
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
        case '/api/v1/diagnostics':
          return json({'ok': true, 'monitor': true});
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

  test('diagnostics bind only to a verified login and follow token rotation', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('tm-login-diag');
    final log = Diagnostics.instance = await Diagnostics.forTesting(dir);
    addTearDown(() async {
      log.dispose();
      await log.settle();
      await dir.delete(recursive: true);
    });
    final lobby = await open();
    await log.settle();
    await log.flush();
    final uploads = requests.where((r) => r.url.path.endsWith('/diagnostics'));
    expect(uploads, isEmpty);
    await lobby.tryLocal('原房主');
    await log.settle();
    await log.flush();
    expect(lobby.signedIn, isTrue);
    expect(uploads.single.headers['authorization'], 'Bearer access');
    expect(uploads.single.body, isNot(contains('原房主')));
    expect(uploads.single.body, isNot(contains('test-device')));
    expect(log.monitor, isTrue);
    expired = true;
    await lobby.refresh();
    await log.flush();
    expect(uploads, hasLength(2));
    expect(uploads.last.headers['authorization'], 'Bearer renewed');
    expect(uploads.last.body, isNot(contains('Bearer renewed')));
    await lobby.logout();
    await log.flush();
    expect(uploads, hasLength(2));
    expect(log.monitor, isFalse);
  });

  test('another device can update both pictures and names without changing identity or channel', () async {
    vault.saved = jsonEncode({'nickname': '原房主', 'token': 'existing'});
    final lobby = await open();
    await lobby.refresh();
    final scope = lobby.accountScope;
    final original = lobby.spaces.single;
    final detail = SpaceDetail({
      'name': '新名称', 'selfId': 'owner', 'role': 'owner', 'avatarVersion': 'v1',
      'channels': [], 'members': [
        {'id': 'owner', 'nickname': '新昵称', 'avatarVersion': 'v2'},
      ],
    });
    await lobby.observeProfile(original, detail);
    expect(lobby.spaces.single.name, '新名称');
    expect(lobby.serverPortrait(lobby.spaces.single), isNotNull);
    expect(lobby.portrait, isNotNull);
    expect(lobby.savedName, '新昵称');
    expect(lobby.accountScope, scope);
    expect(jsonDecode(vault.saved!)['deviceKey'], 'test-device');
  });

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

  test('same nickname switches accounts, renews independently and logs out only the selected device', () async {
    distinct = true;
    final phone = await open();
    await phone.tryLocal('同名');
    expect(phone.spaces, isEmpty);
    expect(phone.accountSuffix, '00112233');
    await phone.recover(recovery, confirm: (preview) async {
      expect(preview.suffix, '44556677');
      expect(preview.firstSpace, '桌面小队');
      expect(preview.spaceCount, 1);
      return true;
    });
    expect(phone.accountSuffix, '44556677');
    expect(phone.spaces.single.owner, isTrue);
    expect(phone.savedAccounts.single, contains('00112233'));
    expect(vault.saved, isNot(contains(recovery)));
    final snapshot = jsonDecode(vault.saved!);
    expect(snapshot['deviceKey'], 'pc-key');
    expect(snapshot['previous'].single['deviceKey'], 'phone-key');
    expired = true;
    final reboot = await open();
    await reboot.refresh();
    expect(reboot.spaces.single.owner, isTrue);
    expect(reboot.accountSuffix, '44556677');
    await reboot.switchBack(0);
    expect(reboot.accountSuffix, '00112233');
    expect(reboot.spaces, isEmpty);
    expect(reboot.savedAccounts.single, contains('44556677'));
    await reboot.logout();
    expect(requests.last.headers['authorization'], 'Bearer phone-key');
    expect(reboot.signedIn, isFalse);
    expect(reboot.savedName, '同名');
    expect(vault.saved, isNot(contains('phone-key')));
    await reboot.refresh();
    expect(reboot.accountSuffix, '44556677');
    expect(reboot.spaces.single.owner, isTrue);
    expect(requests.where((r) => r.url.path.endsWith('/local')), hasLength(1));
  });

  test('cancel, invalid recovery, account mismatch and storage failure all preserve the current login', () async {
    distinct = true;
    final phone = await open();
    await phone.tryLocal('同名');
    final original = vault.saved;
    await phone.recover('invalid');
    expect(phone.error, isNotNull);
    expect(vault.saved, original);
    await phone.recover(recovery, confirm: (_) async => false);
    expect(vault.saved, original);
    expect(requests.last.url.path, '/api/v1/auth/logout');
    expect(requests.last.headers['authorization'], 'Bearer pc-token');
    mismatch = true;
    await phone.recover(recovery);
    expect(phone.error, isNotNull);
    expect(vault.saved, original);
    mismatch = false;
    vault.failWrite = true;
    await phone.recover(recovery);
    expect(phone.error, contains('安全保存'));
    expect(vault.saved, original);
    expect(phone.signedIn, isTrue);
    expect(phone.accountSuffix, '00112233');
    expect(phone.spaces, isEmpty);
    expect(phone.savedAccounts, isEmpty);
    expect(requests.where((r) => r.url.path.endsWith('/logout')).every(
      (r) => r.headers['authorization'] == 'Bearer pc-token',
    ), isTrue);
  });

  test('foreground sync preserves the list offline and ignores the previous account after switching', () async {
    distinct = true;
    final phone = await open();
    await phone.tryLocal('同名');
    hasSpace = true;
    await phone.refreshOnResume();
    expect(phone.spaces.single.owner, isTrue);
    offline = true;
    await phone.refreshOnResume();
    expect(phone.spaces.single.owner, isTrue);
    expect(phone.error, isNull);
    offline = false;
    hasSpace = false;
    freezeMobile = Completer<void>();
    final pending = phone.refreshOnResume();
    await Future<void>.delayed(Duration.zero);
    await phone.recover(recovery);
    freezeMobile!.complete();
    await pending;
    expect(phone.accountSuffix, '44556677');
    expect(phone.spaces.single.owner, isTrue);
  });

  testWidgets('empty mobile lobby switches directly and both profile and saved login allow switching', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    distinct = true;
    final phone = await open();
    await phone.tryLocal('同名');
    Future<void> render(LobbyController lobby) async {
      await tester.pumpWidget(MaterialApp(
        home: HomePage(key: ObjectKey(lobby), controller: room, lobby: lobby, updateService: updates),
      ));
      await tester.pumpAndSettle();
    }
    await render(phone);
    expect(find.text('账号尾号 00112233'), findsOneWidget);
    final existing = find.byKey(const Key('recover_login'));
    await tester.ensureVisible(existing);
    await tester.pumpAndSettle();
    await tester.tap(existing);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('recovery_code')), recovery);
    await tester.tap(find.byKey(const Key('confirm_entry')));
    await tester.pumpAndSettle();
    expect(find.textContaining('44556677'), findsOneWidget);
    expect(phone.accountSuffix, '00112233');
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();
    expect(find.text('账号尾号 44556677'), findsOneWidget);
    expect(find.text('桌面小队'), findsOneWidget);
    await tester.tap(find.byTooltip('个人资料'));
    await tester.pumpAndSettle();
    expect(find.text('登录已有账号'), findsOneWidget);
    await tester.tap(find.textContaining('切回 同名'));
    await tester.pumpAndSettle();
    expect(phone.accountSuffix, '00112233');
    final reboot = await open();
    await render(reboot);
    expect(find.byKey(const Key('resume_login')), findsOneWidget);
    expect(existing, findsOneWidget);
    expect(find.textContaining('切回 同名'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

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
