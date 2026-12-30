import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/app.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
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

  @override
  String get platformName => 'windows';

  @override
  bool get supportsGlobalPtt => true;

  @override
  bool get supportsExplicitAudioDeviceSelection => true;
}

void main() {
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
    expect(lobby.endpoint, 'http://127.0.0.1:8780');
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

  testWidgets(
    'login without an address, create a space, join voice and retain membership',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _WidgetDesktopBridge();
      final liveKit = _WidgetFakeLiveKit();
      final store = InMemoryProfileStore(
        const UserProfileSettings(
          clientId: 'widget-client-1',
          serverUrl: '',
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
        const space = {
          'id': 'space-a',
          'name': '周五开黑车队',
          'role': 'owner',
          'memberCount': 1,
          'inviteCode': 'TS-TEST-0001',
        };
        if (request.url.path == '/api/v1/auth/options') {
          return jsonResp({
            'service': 'tuomeng-server',
            'local': true,
            'providers': [],
          }, 200);
        }
        if (request.url.path == '/api/v1/auth/local') {
          return jsonResp({'user': user, 'token': 'demo'}, 201);
        }
        if (request.url.path == '/api/v1/spaces') {
          expect(request.headers['authorization'], 'Bearer demo');
          return request.method == 'GET'
              ? jsonResp({'user': user, 'spaces': []}, 200)
              : jsonResp(space, 201);
        }
        if (request.url.path == '/api/v1/spaces/space-a/voice') {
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
      expect(roomController.settings.serverUrl, 'http://127.0.0.1:8780');

      // 输入昵称并切换到建房页创建房间
      await tester.enterText(find.byKey(const Key('nickname_field')), '艾丽丝');
      await tester.tap(find.byKey(const Key('local_login')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('create_room_button')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('room_name_field')),
        '周五开黑车队',
      );
      await tester.tap(find.byKey(const Key('confirm_entry')));
      await tester.pumpAndSettle();
      expect(roomController.isInRoom, isFalse);
      await tester.tap(find.text('加入语音'));
      await tester.pumpAndSettle();
      expect(find.text('更换邀请码'), findsNothing);

      // 验证进入语音房间 UI
      expect(find.text('周五开黑车队'), findsOneWidget);
      expect(find.textContaining('仅网络指标，非嘴到耳总延迟'), findsOneWidget);
      expect(find.text('艾丽丝'), findsOneWidget);
      expect(find.text('鲍勃'), findsOneWidget);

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
      expect(find.text('正在说话'), findsOneWidget);
      expect(find.textContaining('24 ms'), findsOneWidget);

      // 切换手动静音
      await tester.tap(find.byKey(const Key('mute_toggle_button')));
      await tester.pumpAndSettle();
      expect(find.text('已手动静音'), findsOneWidget);

      // 发送临时聊天消息
      await tester.enterText(find.byKey(const Key('chat_input_field')), '中路集合');
      await tester.tap(find.byKey(const Key('chat_send_button')));
      await tester.pumpAndSettle();
      expect(find.text('中路集合'), findsOneWidget);

      // 点击离房，回到首页并释放房间定时器
      await tester.tap(find.byKey(const Key('leave_room_button')));
      await tester.pumpAndSettle();
      expect(find.text('托梦'), findsOneWidget);
      expect(roomController.isInRoom, isFalse);
      expect(find.text('周五开黑车队'), findsOneWidget);
      expect(find.text('我的服务器'), findsOneWidget);
    },
  );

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

      expect(find.text('回声消除（AEC）'), findsOneWidget);
      expect(find.text('背景降噪（NS）'), findsOneWidget);
      expect(find.text('自动增益（AGC）'), findsOneWidget);
      expect(find.text('Windows 后台全局按键（含鼠标侧键）'), findsOneWidget);

      // 关闭自动增益（AGC）并验证持久化状态同步
      await tester.tap(find.text('自动增益（AGC）'));
      await tester.pumpAndSettle();
      expect(roomController.settings.audioProcessing.autoGainControl, isFalse);
    },
  );
}
