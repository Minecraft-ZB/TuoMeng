import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuomeng/app.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/home/home_page.dart';
import 'package:tuomeng/features/settings/settings_page.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _WidgetFakeLiveKit implements LiveKitAdapter {
  final StreamController<Set<String>> speakers =
      StreamController<Set<String>>.broadcast();
  final StreamController<List<LiveKitRemoteParticipantSnapshot>> remotes =
      StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();
  final StreamController<LiveKitDataMessage> data =
      StreamController<LiveKitDataMessage>.broadcast();
  final StreamController<NetworkMetricsSnapshot> metrics =
      StreamController<NetworkMetricsSnapshot>.broadcast();
  final StreamController<bool> hostMuted = StreamController<bool>.broadcast();
  final StreamController<RoomConnectionPhase> phase =
      StreamController<RoomConnectionPhase>.broadcast();
  final StreamController<LiveKitDisconnectInfo> disconnected =
      StreamController<LiveKitDisconnectInfo>.broadcast();

  @override
  Stream<Set<String>> get activeSpeakersStream => speakers.stream;

  @override
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream =>
      remotes.stream;

  @override
  Stream<LiveKitDataMessage> get dataMessagesStream => data.stream;

  @override
  Stream<NetworkMetricsSnapshot> get networkMetricsStream => metrics.stream;

  @override
  Stream<bool> get localHostMutedStream => hostMuted.stream;

  @override
  Stream<RoomConnectionPhase> get connectionPhaseStream => phase.stream;

  @override
  Stream<LiveKitDisconnectInfo> get disconnectedStream => disconnected.stream;

  @override
  Future<void> connect({
    required String url,
    required String token,
    required AudioProcessingSettings audioProcessing,
    required bool initialMicEnabled,
    String? inputDeviceId,
    String? outputDeviceId,
  }) async {
    phase.add(RoomConnectionPhase.connected);
  }

  @override
  Future<void> setMicrophoneEnabled(
    bool enabled, {
    required AudioProcessingSettings audioProcessing,
    String? inputDeviceId,
    bool forceRestartTrack = false,
  }) async {}

  @override
  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  }) async {}

  @override
  Future<void> publishData({
    required String topic,
    required List<int> payload,
    bool reliable = true,
  }) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await speakers.close();
    await remotes.close();
    await data.close();
    await metrics.close();
    await hostMuted.close();
    await phase.close();
    await disconnected.close();
  }
}

class _Vault extends LoginVault {
  final values = <String, String?>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async {
    values[key] = value;
  }
}

class _WidgetDesktopBridge extends FallbackPlatformBridge {
  _WidgetDesktopBridge() : super(profileId: 'alice');

  int deviceQueries = 0;

  @override
  Future<List<PlatformAudioDevice>> listAudioDevices() async {
    deviceQueries++;
    return const [
      PlatformAudioDevice(
        id: 'test-mic',
        label: '测试麦克风',
        kind: AudioDeviceKind.input,
      ),
      PlatformAudioDevice(
        id: 'test-speaker',
        label: '测试扬声器',
        kind: AudioDeviceKind.output,
      ),
    ];
  }

  @override
  String get platformName => 'windows';

  @override
  PlatformUpdateKind get supportedUpdateKind =>
      PlatformUpdateKind.windowsInnoInstaller;

  @override
  bool get supportsGlobalPtt => true;

  @override
  bool get supportsExplicitAudioDeviceSelection => true;
}

void main() {
  test(
    'fresh Windows install never probes loopback; retry keeps the invited service',
    () async {
      final bridge = _WidgetDesktopBridge();
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        if (requests.length == 1) throw const SocketException('offline');
        return http.Response(
          '{"service":"tuomeng-server","local":true,"beta":true,"providers":[]}',
          200,
        );
      });
      final room = VoiceRoomController(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(httpClient: client),
        liveKitAdapter: _WidgetFakeLiveKit(),
      );
      final lobby = LobbyController(room, vault: _Vault(), packaged: '');
      addTearDown(() async {
        lobby.dispose();
        room.dispose();
        client.close();
        await bridge.dispose();
      });
      await room.initialize();
      await lobby.start();
      expect(lobby.endpoint, isEmpty);
      expect(lobby.error, isNull);
      expect(requests, isEmpty);
      const base = 'https://voice.example.com/service';
      await lobby.selectService(base, code: 'TS-TEST-0001');
      expect(lobby.ready, isFalse);
      expect(lobby.error, contains('重试'));
      expect(room.settings.serverUrl, isEmpty);
      await lobby.retryConnection();
      expect(requests, [
        Uri.parse('$base/api/v1/auth/options'),
        requests.first,
      ]);
      expect(lobby.ready && lobby.beta, isTrue);
      expect(lobby.pendingCode, 'TS-TEST-0001');
      expect(room.settings.serverUrl, base);
    },
  );

  test(
    'Windows uses the bundled HTTPS file ahead of saved preferences',
    () async {
      final folder = Directory.systemTemp.createTempSync('tuomeng-test-');
      final file = File(p.join(folder.path, 'tuomeng-endpoint.txt'));
      final requests = <Uri>[];
      final httpClient = MockClient((request) async {
        requests.add(request.url);
        return http.Response(
          '{"service":"tuomeng-server","providers":[]}',
          200,
        );
      });
      final bridge = _WidgetDesktopBridge();
      const old = 'https://old.example.com';
      final room = VoiceRoomController(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(
          const UserProfileSettings(clientId: 'test', serverUrl: old),
        ),
        apiClient: TuoMengApiClient(httpClient: httpClient),
        liveKitAdapter: _WidgetFakeLiveKit(),
      );
      addTearDown(() async {
        room.dispose();
        httpClient.close();
        await bridge.dispose();
        folder.deleteSync(recursive: true);
      });
      await room.initialize();
      final servicesVault=_Vault();
      Future<LobbyController> open([String packaged = '']) async {
        final lobby = LobbyController(
          room,
          packaged: packaged,
          executable: p.join(folder.path, 'tuomeng.exe'),
          vault: servicesVault,
        );
        addTearDown(lobby.dispose);
        await lobby.start();
        return lobby;
      }

      final plain = await open();
      expect(plain.fixedService, isFalse);
      expect(plain.endpoint, old);
      expect(file.existsSync(), isFalse);
      requests.clear();
      for (final invalid in [
        '',
        'http://127.0.0.1:8780',
        'https://user@voice.example.com',
        'https://voice.example.com?foo=bar',
        'https://voice.example.com\nhttps://other.example.com',
      ]) {
        file.writeAsStringSync(invalid);
        final blocked = await open();
        expect(blocked.fixedService, isTrue);
        expect(blocked.ready, isFalse);
        expect(blocked.error, contains('配置'));
        expect(requests, isEmpty);
      }

      const config = 'https://voice.example.com/dreamlink/\r\n';
      file.writeAsStringSync(config);
      final bundled = await open();
      expect(bundled.endpoint, 'https://voice.example.com/dreamlink');
      expect(bundled.fixedService, isTrue);
      expect(bundled.ready, isTrue);
      await bundled.selectService(old);
      expect(requests.single.path, '/dreamlink/api/v1/auth/options');
      expect(requests.single.host, 'voice.example.com');
      expect(room.settings.serverUrl, bundled.endpoint);
      final compiled = await open('https://build.example.com');
      expect(compiled.endpoint, 'https://build.example.com');
      expect(requests.last.host, 'build.example.com');
      expect(file.readAsStringSync(), config);
      await compiled.selectService('http://untrusted.example.com',confirmed:true);
      expect(requests.last.host,'build.example.com');
      const alternate='https://alternate.example.com/custom';
      await compiled.selectService(alternate,confirmed:true);
      expect(compiled.usingCustomService,isTrue);
      expect(requests.last.host,'alternate.example.com');
      final restored=await open('https://build.example.com');
      expect(restored.endpoint,alternate);
      await restored.selectService(restored.defaultService!,confirmed:true);
      final reset=await open('https://build.example.com');
      expect(reset.endpoint,'https://build.example.com');
      expect(requests.last.host,'build.example.com');
    },
  );

  testWidgets(
    'private beta requires a hidden code once and rejects old TM invites',
    (tester) async {
      const code = 'example-beta-value';
      const user = {'nickname': '清风', 'id': 'test-user'};
      final logins = <Object?>[];
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        http.Response json(Object body) =>
            http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        switch (request.url.path) {
          case '/api/v1/auth/options':
            return json({
              'service': 'tuomeng-server',
              'providers': [],
              'local': true,
              'beta': true,
            });
          case '/api/v1/auth/local':
            logins.add(jsonDecode(request.body));
            return json({'user': user, 'token': 'demo'});
          case '/api/v1/spaces':
            return json({'user': user, 'spaces': []});
          default:
            return http.Response('{}', 404);
        }
      });
      final bridge = _WidgetDesktopBridge();
      final vault = _Vault();
      final room = VoiceRoomController(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(httpClient: client),
        liveKitAdapter: _WidgetFakeLiveKit(),
      );
      final updates = TuoMengUpdateService(
        bridge: bridge,
        isInActiveCall: () => false,
        httpClient: client,
      );
      await room.initialize();
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': '  $code  '};
        return null;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        room.dispose();
        updates.dispose();
        client.close();
        await bridge.dispose();
      });
      Future<LobbyController> open() async {
        final lobby = LobbyController(
          room,
          packaged: 'https://voice.example.com',
          vault: vault,
        );
        addTearDown(lobby.dispose);
        await lobby.start();
        await tester.pumpWidget(
          MaterialApp(
            home: HomePage(
              key: UniqueKey(),
              controller: room,
              lobby: lobby,
              updateService: updates,
            ),
          ),
        );
        await tester.pumpAndSettle();
        return lobby;
      }

      final login = await open();
      final field = find.byKey(const Key('beta_code_field'));
      final submit = find.byKey(const Key('local_login'));
      expect(tester.widget<TextField>(field).obscureText, isTrue);
      expect(find.textContaining('本地试用'), findsNothing);
      expect(find.text('使用好友邀请'), findsNothing);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      tester.view.physicalSize = const Size(320, 568);
      await tester.pumpAndSettle();
      await tester.showKeyboard(field);
      tester.view.viewInsets = const FakeViewPadding(bottom: 270);
      await tester.pumpAndSettle();
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      expect(submit.hitTestable(), findsOneWidget);
      tester.view.resetViewInsets();
      tester.view.physicalSize = const Size(770, 526);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('nickname_field')), '清风');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(login.error, contains('请填写内测码'));
      expect(logins, isEmpty);
      await tester.tap(find.byTooltip('粘贴内测码'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, code);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(logins.single, {'nickname': '清风', 'betaCode': code});
      expect(login.signedIn, isTrue);
      expect(vault.values.values.single, isNot(contains(code)));
      expect(jsonEncode(room.settings.toJson()), isNot(contains(code)));
      final returning = await open();
      expect(field, findsNothing);
      await tester.tap(find.byKey(const Key('resume_login')));
      await tester.pumpAndSettle();
      expect(logins, hasLength(1));
      expect(returning.signedIn, isTrue);
      expect(requests.last.headers['authorization'], 'Bearer demo');
      final before = requests.length;
      await returning.join('TM-TEST-0001');
      expect(returning.error, contains('TS'));
      expect(requests, hasLength(before));
    },
  );

  test('the private build opens on its service and never shares loopback', () {
    const base = 'https://voice.example.com';
    expect(
      resolveService(
        'https://old.example.com',
        platform: 'android',
        packaged: base,
      ),
      base,
    );
    expect(resolveService('', platform: 'ios', packaged: ''), isEmpty);
    expect(resolveService(base, platform: 'ios', packaged: ''), base);
    final bridge = _WidgetDesktopBridge();
    final room = VoiceRoomController(
      platformBridge: bridge,
      profileStore: InMemoryProfileStore(),
      apiClient: TuoMengApiClient(),
      liveKitAdapter: _WidgetFakeLiveKit(),
    );
    final lobby = LobbyController(room, vault: _Vault())
      ..endpoint = resolveService('', platform: 'windows', packaged: '');
    addTearDown(() async {
      lobby.dispose();
      room.dispose();
      await bridge.dispose();
    });
    final owned = Space.fromJson({
      'id': 's1',
      'role': 'owner',
      'name': '小队',
      'memberCount': 1,
      'inviteCode': 'TS-TEST-0001',
    });
    expect(InviteLinkParser.parse(lobby.shareLink(owned))!.serverUrl, isNull);
    lobby.inviteBaseUrl = base;
    final shared = InviteLinkParser.parse(lobby.shareLink(owned))!;
    expect(shared.inviteCode, owned.invite);
    expect(shared.serverUrl, base);
    expect(lobby.acceptsHost(shared.serverUrl), isTrue);
    expect(lobby.endpoint, isEmpty);
    expect(
      resolveService(
        'http://127.0.0.1:8780',
        platform: 'windows',
        packaged: '',
      ),
      'http://127.0.0.1:8780',
    );
  });

  const providers = {
    'qq': 'https://graph.qq.com/oauth2.0/authorize?state=example',
    'wechat':
        'https://open.weixin.qq.com/connect/qrconnect?state=example#wechat_redirect',
  };
  for (final provider in providers.entries) {
    testWidgets(
      '${provider.key} login resumes from the saved avatar and keeps invitations on the same service',
      (tester) async {
        const endpoint = 'https://voice.example.com';
        const user = {'id': 'user-A', 'nickname': '清风'};
        final vault = _Vault();
        final opened = <Uri>[];
        final requests = <http.Request>[];
        var polls = 0;
        final httpClient = MockClient((request) async {
          requests.add(request);
          http.Response json(Object data) => http.Response.bytes(
            utf8.encode(jsonEncode(data)),
            200,
            headers: {'Content-Type': 'application/json; charset=utf-8'},
          );
          switch (request.url.path) {
            case '/api/v1/auth/options':
              return json({
                'service': 'tuomeng-server',
                'providers': [provider.key],
                'local': false,
              });
            case '/api/v1/auth/start':
              return json({
                'authorizationUrl': provider.value,
                'pollToken': 'test-ticket',
              });
            case '/api/v1/auth/poll':
              if (++polls == 1) return json({'pending': true});
              return json({'user': user, 'token': 'demo'});
            case '/api/v1/spaces':
              return json({
                'user': user,
                'spaces': [
                  {
                    'id': 's1',
                    'name': '周末开黑',
                    'role': 'member',
                    'memberCount': 2,
                  },
                ],
              });
            default:
              return http.Response('{}', 404);
          }
        });
        final bridge = _WidgetDesktopBridge();
        final room = VoiceRoomController(
          platformBridge: bridge,
          profileStore: InMemoryProfileStore(),
          apiClient: TuoMengApiClient(httpClient: httpClient),
          liveKitAdapter: _WidgetFakeLiveKit(),
        );
        await room.initialize();
        addTearDown(() async {
          room.dispose();
          httpClient.close();
          await bridge.dispose();
        });
        LobbyController makeLobby() => LobbyController(
          room,
          packaged: endpoint,
          vault: vault,
          browser: (uri) async {
            opened.add(uri);
            return true;
          },
        );
        final first = makeLobby();
        await first.start();
        final login = first.authorize(provider.key);
        await tester.pump();
        expect(opened, [Uri.parse(provider.value)]);
        expect(jsonDecode(requests[1].body), {'provider': provider.key});
        expect(first.waiting, isTrue);
        expect(first.signedIn, isFalse);
        expect(polls, 1);
        expect(jsonDecode(requests.last.body), {'pollToken': 'test-ticket'});
        await tester.pump(const Duration(seconds: 2));
        await login;
        expect(polls, 2);
        expect(first.signedIn, isTrue);
        expect(first.waiting, isFalse);
        first.dispose();

        final next = makeLobby();
        addTearDown(next.dispose);
        await next.start();
        expect(next.savedName, '清风');
        expect(next.signedIn, isFalse);
        expect(requests.last.headers['authorization'], isNull);
        await next.refresh(); // The returning player clicks the saved avatar.
        expect(next.signedIn, isTrue);
        expect(next.spaces.single.name, '周末开黑');
        final access=next.access(next.spaces.single);
        expect(next.access(next.spaces.single),same(access),reason:'voice redraws must retain authenticated attachment previews');
        expect(opened, hasLength(1));
        expect(requests.last.headers['authorization'], 'Bearer demo');

        final before = requests.length;
        await next.join(
          'tuomeng://join?server=https%3A%2F%2Fother.example.com&code=TS-TEST-0001',
        );
        expect(next.error, isNotEmpty);
        expect(requests, hasLength(before));
        expect(next.endpoint, endpoint);
        expect(room.settings.serverUrl, endpoint);
        expect(next.signedIn, isTrue);
      },
    );
  }

  for (final guest in [false,true]) {
  testWidgets(
    guest ? 'protected invitation, first voice visit starts muted, next visit is recognized'
          : 'login without an address, create a space, join voice and retain membership',
    (tester) async {
      // The fake desktop has no native audio runner to answer asynchronous
      // playback reference requests after a fast back-to-back reconnect.
      const audio = MethodChannel('tuomeng/windows_audio');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(audio, (call) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(audio, null));
      tester.view.physicalSize = const Size(1200, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _WidgetDesktopBridge();
      final liveKit = _WidgetFakeLiveKit();
      final store = InMemoryProfileStore(
        const UserProfileSettings(
          clientId: 'widget-client-1',
          serverUrl: 'http://127.0.0.1:8780',
          nickname: '',
        ),
      );
      final mockHttp = MockClient((request) async {
        http.Response jsonResp(Object payload, int status) =>
            http.Response.bytes(
              utf8.encode(jsonEncode(payload)),
              status,
              headers: const <String, String>{
                'content-type': 'application/json; charset=utf-8',
              },
            );
        const user = {'nickname': '艾丽丝', 'id': 'user-A'};
        final space = {
          'id': 'space-a',
          'name': '周五开黑车队',
          'role': guest ? 'member' : 'owner',
          'memberCount': 1,
          if (guest) 'joinId': 'TS-TEST-0001' else 'inviteCode': 'TS-TEST-0001',
          'locked': guest,
        };
        if (request.url.path == '/api/v1/auth/options') {
          return jsonResp({
            'service': 'tuomeng-server',
            'local': true,
            'providers': [],
          }, 200);
        }
        if (request.url.path == '/api/v1/auth/local') {
          expect(jsonDecode(request.body), {'nickname': '艾丽丝'});
          return jsonResp({'user': user, 'token': 'demo'}, 201);
        }
        if (request.url.path == '/api/v1/spaces') {
          expect(request.headers['authorization'], 'Bearer demo');
          return request.method == 'GET'
              ? jsonResp({'user': user, 'spaces': []}, 200)
              : jsonResp(space, 201);
        }
        if (request.url.path == '/api/v1/spaces/join') {
          expect(jsonDecode(request.body), {'inviteCode':'TS-TEST-0001', 'password':'demo guest'});
          return jsonResp(space, 200);
        }
        if (request.url.path == '/api/v1/spaces/space-a') {
          return jsonResp({
            ...space,
            'selfId': 'user-A',
            'channels': [
              {
                'id': 'default',
                'name': '大厅',
                'isDefault': true,
                'voiceCount': 1,
              },
              {'id': 'chat', 'name': '队伍聊天', 'kind': 'text'},
            ],
            'members': [
              {
                ...user,
                'role': guest ? 'member' : 'owner',
                'participantId': 'p_alice',
                'channelId': 'default',
              },
            ],
          }, 200);
        }
        if (request.url.path ==
            '/api/v1/spaces/space-a/channels/chat/messages') {
          expect(request.headers['authorization'], 'Bearer demo');
          if (request.method == 'GET') {
            return jsonResp({'messages': [], 'hasMore': false}, 200);
          }
          return jsonResp({
            'id': 1,
            'userId': 'user-A',
            'nickname': '艾丽丝',
            'text': jsonDecode(request.body)['text'],
            'createdAt': '2026-12-30T14:00:00Z',
          }, 201);
        }
        if (request.url.path == '/api/v1/spaces/space-a/voice') {
          expect(jsonDecode(request.body)['deviceKind'], 'desktop');
          return jsonResp(<String, Object?>{
            'roomId': 'rm_ui',
            'roomName': '周五开黑车队',
            'participantId': 'p_alice',
            'nickname': '艾丽丝',
            'role': 'host',
            'isLocked': false,
            'isHostMuted': false,
            'sessionToken': 'tok_ui',
            'sessionExpiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 15))
                .toIso8601String(),
            'livekitUrl': 'ws://127.0.0.1:7880',
            'livekitToken': 'lk_ui',
          }, 201);
        }
        if (request.url.path.endsWith('/state')) {
          return jsonResp(<String, Object?>{
            'roomId': 'rm_ui',
            'roomName': '周五开黑车队',
            'isLocked': false,
            'inviteActive': false,
            'members': <Map<String, Object?>>[
              <String, Object?>{
                'participantId': 'p_alice',
                'nickname': '艾丽丝',
                'role': 'host',
                'isHostMuted': false,
              },
              <String, Object?>{
                'participantId': 'p_bob',
                'nickname': '鲍勃',
                'deviceKind': 'mobile',
                'role': 'member',
                'isHostMuted': false,
              },
            ],
          }, 200);
        }
        return jsonResp(const <String, Object?>{'ok': true}, 200);
      });

      final roomController = VoiceRoomController(
        platformBridge: bridge,
        profileStore: store,
        apiClient: TuoMengApiClient(httpClient: mockHttp),
        liveKitAdapter: liveKit,
      );
      final updateService = TuoMengUpdateService(
        bridge: bridge,
        isInActiveCall: () => roomController.isInActiveCall,
        httpClient: mockHttp,
      );

      await roomController.initialize();
      addTearDown(() async {
        roomController.dispose();
        updateService.dispose();
        await bridge.dispose();
      });

      await tester.pumpWidget(
        TuoMengApp(
          roomController: roomController,
          updateService: updateService,
          autoInitialize: false,
          vault: _Vault(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('托梦'), findsOneWidget);
      expect(find.text('Profile: alice'), findsOneWidget);

      expect(find.byKey(const Key('server_url_field')), findsNothing);
      expect(find.byKey(const Key('beta_code_field')), findsNothing);
      expect(roomController.settings.serverUrl, 'http://127.0.0.1:8780');
      expect(bridge.deviceQueries, 0);

      // 输入昵称并切换到建房页创建房间
      await tester.enterText(find.byKey(const Key('nickname_field')), '艾丽丝');
      await tester.tap(find.byKey(const Key('local_login')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key(guest ? 'join_room_button':'create_room_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(Key(guest ? 'invite_code_field':'room_name_field')),
        guest ? 'TS-TEST-0001':'周五开黑车队',
      );
      if(guest) await tester.enterText(find.byKey(const Key('server_password_field')), 'demo guest');
      await tester.tap(find.byKey(const Key('confirm_entry')));
      await tester.pumpAndSettle();
      expect(roomController.isInRoom, isFalse);
      expect(bridge.deviceQueries, 0);
      expect(find.text('TS-TEST-0001'), findsOneWidget);
      expect(find.byKey(const Key('chat_input_field')), findsOneWidget);
      await tester.tap(find.byKey(const Key('space_channel_default')));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      await tester.tap(find.text('加入语音'));
      await tester.pumpAndSettle();
      if (guest) {
        expect(find.byKey(const Key('first_voice_notice')), findsOneWidget);
        expect(roomController.isManualMuted, isTrue);
        expect(roomController.isMicActivelyPublishing, isFalse);
        await roomController.toggleMute();
        expect(roomController.isManualMuted, isTrue);
        await tester.tap(find.text('知道了，保持闭麦'));
        await tester.pumpAndSettle();
        expect(roomController.isManualMuted, isTrue);
        await tester.tap(find.byKey(const Key('leave_room_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('加入语音'));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('first_voice_notice')), findsNothing);
        expect(roomController.isInRoom, isTrue);
        await roomController.leaveRoom();
        await tester.pumpAndSettle();
        return;
      }
      expect(bridge.deviceQueries, 1);
      expect(roomController.inputDevices.single.id, 'test-mic');
      expect(find.text('更换邀请码'), findsNothing);

      // 验证进入语音房间 UI
      expect(find.text('周五开黑车队'), findsOneWidget);
      expect(find.byKey(const Key('server_rail_space-a')),findsOneWidget);
      expect(find.byKey(const Key('space_channel_default')),findsOneWidget);
      await tester.tap(find.byKey(const Key('voice_network')));
      await tester.pumpAndSettle();
      expect(find.textContaining('延迟只计算网络往返时间'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.textContaining('艾丽丝'), findsWidgets);
      for (final key in ['voice_card_p_bob', 'voice_peer_p_bob']) {
        final member = find.byKey(ValueKey(key));
        expect(member, findsOneWidget);
        expect(find.descendant(of: member, matching: find.text('鲍勃')), findsOneWidget);
        expect(find.descendant(of: member, matching: find.byTooltip('手机端')), findsOneWidget);
      }

      // 触发说话指示灯与实时网络统计
      liveKit.speakers.add(<String>{'p_bob'});
      liveKit.metrics.add(
        NetworkMetricsSnapshot(
          rttMs: 24,
          packetLossPercent: 0.5,
          updatedAt: DateTime.now(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('正在说话'), findsWidgets);
      expect(find.textContaining('24 ms'), findsWidgets);

      // 切换手动静音
      await tester.tap(find.byKey(const Key('mute_toggle_button')));
      await tester.pumpAndSettle();
      expect(find.text('已手动静音'), findsOneWidget);

      // 通话中只能在文字频道收发消息，切频道后不改变闭麦。
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      await tester.tap(find.byKey(const Key('space_channel_chat')));
      await tester.pumpAndSettle();
      expect(roomController.isInRoom, isTrue);
      expect(roomController.isManualMuted, isTrue);
      expect(find.textContaining('长期保存'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('chat_input_field')), '中路集合');
      await tester.tap(find.byKey(const Key('chat_send_button')));
      await tester.pumpAndSettle();
      expect(find.text('中路集合'), findsOneWidget);

      // Shrinking to a phone layout must preserve the call and manual mute.
      tester.view.physicalSize = const Size(320, 568);
      await tester.pumpAndSettle();
      expect(find.byTooltip('频道列表'),findsOneWidget);
      expect(find.byKey(const Key('chat_input_field')),findsOneWidget);
      await tester.pumpAndSettle();
      await tester.showKeyboard(find.byKey(const Key('chat_input_field')));
      tester.view.viewInsets = const FakeViewPadding(bottom: 270);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('chat_send_button')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('mute_toggle_button')).hitTestable(),
        findsOneWidget,
      );
      expect(roomController.isManualMuted, isTrue);
      tester.view.physicalSize = const Size(568, 320);
      tester.view.viewInsets = const FakeViewPadding(bottom: 180);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('chat_send_button')).hitTestable(),
        findsOneWidget,
      );
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();

      // 横屏挂断仍停在文字频道，展开频道抽屉可以返回服务器首页。
      await tester.tap(find.byKey(const Key('leave_room_button')));
      await tester.pumpAndSettle();
      expect(roomController.isInRoom, isFalse);
      expect(find.byKey(const Key('chat_input_field')),findsOneWidget);
      await tester.tap(find.byTooltip('频道列表'));
      await tester.pumpAndSettle();
      expect(find.text('周五开黑车队'), findsWidgets);
      await tester.tap(find.byKey(const Key('server_home')));
      await tester.pumpAndSettle();
      expect(find.text('我的服务器'), findsOneWidget);
    },
  );
  }

  testWidgets(
    'SettingsPage renders AEC/NS/AGC toggles and Windows global PTT presets',
    (tester) async {
      final bridge = _WidgetDesktopBridge();
      final liveKit = _WidgetFakeLiveKit();
      final roomController = VoiceRoomController(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        liveKitAdapter: liveKit,
      );
      final updateService = TuoMengUpdateService(
        bridge: bridge,
        isInActiveCall: () => false,
        publicKeyBase64: base64Encode(List<int>.filled(32, 11)),
        httpClient: MockClient((_) async => http.Response('{}', 404)),
      );
      await roomController.initialize();
      addTearDown(() async {
        roomController.dispose();
        updateService.dispose();
        await bridge.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: SettingsPage(
            controller: roomController,
            updateService: updateService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('回声消除'), findsOneWidget);
      expect(find.text('背景降噪'), findsOneWidget);
      await tester.tap(find.text('按键说话'));
      await tester.pumpAndSettle();
      expect(find.text('全局说话键'), findsOneWidget);
      await tester.ensureVisible(find.text('自动调节音量'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自动调节音量'));
      await tester.pumpAndSettle();
      expect(roomController.settings.audioProcessing.autoGainControl, isFalse);
      final balance = find.text('自动平衡队友音量');
      expect(roomController.settings.autoBalanceTeammates, isTrue);
      await tester.ensureVisible(balance);
      await tester.pumpAndSettle();
      await tester.tap(balance);
      await tester.pumpAndSettle();
      expect(roomController.settings.autoBalanceTeammates, isFalse);
      expect(roomController.settings.audioProcessing.autoGainControl, isFalse);
      final cues = find.text('频道进出提示音');
      await tester.ensureVisible(cues);
      await tester.pumpAndSettle();
      await tester.tap(cues);
      await tester.pumpAndSettle();
      expect(roomController.channelSoundsEnabled, isFalse);
      await tester.tap(find.text('更新'));
      await tester.pumpAndSettle();
      expect(find.text('自动检查更新'), findsOneWidget);
      expect(find.text('空闲时自动更新'), findsOneWidget);
      await tester.ensureVisible(find.text('空闲时自动更新'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('空闲时自动更新'));
      await tester.pumpAndSettle();
      expect(roomController.settings.autoUpdateWhenIdle, isTrue);
      await tester.tap(find.text('自动检查更新'));
      await tester.pumpAndSettle();
      expect(roomController.settings.autoCheckUpdates, isFalse);
      expect(roomController.settings.autoUpdateWhenIdle, isFalse);
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();

      // Opening audio settings lists devices. Merely starting the app still
      // must not trigger a Windows audio session (covered above).
      await tester.ensureVisible(find.byTooltip('刷新设备列表'));
      await tester.pumpAndSettle();
      expect(find.textContaining('影响所有通话软件'), findsOneWidget);
      expect(find.text('打开 Windows 通信设置'), findsOneWidget);
      expect(bridge.deviceQueries, 1);
      expect(roomController.inputDevices.single.label, '测试麦克风');
      expect(roomController.outputDevices.single.label, '测试扬声器');
      expect(find.byTooltip('刷新设备列表'), findsOneWidget);
    },
  );
}
