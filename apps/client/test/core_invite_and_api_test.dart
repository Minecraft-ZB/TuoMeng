import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
import 'package:tuomeng/platform/platform_bridge_factory.dart';

class _TempDirBridge extends FallbackPlatformBridge {
  _TempDirBridge({required super.profileId, required this.dirPath});

  final String dirPath;

  @override
  Future<String> getProfileStorageDirectory() async => dirPath;
}

void main() {
  group('InviteLinkParser & profile arg parsing', () {
    test('parses tuomeng://join?server=...&code=...', () {
      const link =
          'tuomeng://join?server=https%3A%2F%2Fvoice.example.com%3A8780%2F&code=TM-ABCD-1234';
      final parsed = InviteLinkParser.parse(link);
      expect(parsed, isNotNull);
      expect(parsed!.serverUrl, 'https://voice.example.com:8780');
      expect(parsed.inviteCode, 'TM-ABCD-1234');
    });

    test('parses https://<host>/#join?server=...&code=...', () {
      const link =
          'https://voice.example.com/#join?server=http%3A%2F%2F127.0.0.1%3A8780&code=TM-9999-8888';
      final parsed = InviteLinkParser.parse(link);
      expect(parsed, isNotNull);
      expect(parsed!.serverUrl, 'http://127.0.0.1:8780');
      expect(parsed.inviteCode, 'TM-9999-8888');
    });

    test('parses plain invite code without server url', () {
      final parsed = InviteLinkParser.parse('tm-ab12-cd34');
      expect(parsed, isNotNull);
      expect(parsed!.serverUrl, isNull);
      expect(parsed.inviteCode, 'TM-AB12-CD34');
    });

    test('rejects invalid scheme or malformed invite links', () {
      expect(InviteLinkParser.parse('ftp://example.com/file'), isNull);
      expect(InviteLinkParser.parse('tuomeng://unknown?code=TM-1234'), isNull);
      expect(InviteLinkParser.parse('tuomeng://join?server=http://127.0.0.1:8780'), isNull);
      expect(InviteLinkParser.normalizeServerUrl('javascript:alert(1)'), isNull);
    });

    test('parses and sanitizes --profile CLI arguments', () {
      expect(parseProfileArg(const <String>[]), 'default');
      expect(parseProfileArg(const <String>['--profile=alice']), 'alice');
      expect(parseProfileArg(const <String>['--profile', 'bob-2']), 'bob-2');
      expect(parseProfileArg(const <String>['--profile=../hack']), '.._hack');
      expect(sanitizeProfileId('..'), 'default');
    });

    test('FileBackedProfileStore isolates two profiles on disk', () async {
      final root = await Directory.systemTemp.createTemp('tuomeng_profile_test_');
      try {
        final storeA = FileBackedProfileStore(
          bridge: _TempDirBridge(profileId: 'alice', dirPath: '${root.path}/alice'),
        );
        final storeB = FileBackedProfileStore(
          bridge: _TempDirBridge(profileId: 'bob', dirPath: '${root.path}/bob'),
        );

        final loadedA = await storeA.load();
        final loadedB = await storeB.load();
        expect(loadedA.clientId, isNot(equals(loadedB.clientId)));

        await storeA.save(
          loadedA.copyWith(serverUrl: 'http://127.0.0.1:8780', nickname: 'Alice'),
        );
        await storeB.save(
          loadedB.copyWith(serverUrl: 'http://127.0.0.1:8780', nickname: 'Bob'),
        );

        expect((await storeA.load()).nickname, 'Alice');
        expect((await storeB.load()).nickname, 'Bob');
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('TuoMengApiClient protocol & error code mapping', () {
    test('maps every fixed error code in docs/protocol-v1.md', () {
      final cases = <String, ApiErrorCode>{
        'INVALID_INPUT': ApiErrorCode.invalidInput,
        'UNAUTHORIZED': ApiErrorCode.unauthorized,
        'CREATE_SECRET_REQUIRED': ApiErrorCode.createSecretRequired,
        'FORBIDDEN_HOST_ONLY': ApiErrorCode.forbiddenHostOnly,
        'ROOM_LOCKED': ApiErrorCode.roomLocked,
        'PARTICIPANT_KICKED': ApiErrorCode.participantKicked,
        'ROOM_NOT_FOUND': ApiErrorCode.roomNotFound,
        'INVITE_INVALID_OR_REVOKED': ApiErrorCode.inviteInvalidOrRevoked,
        'ROOM_FULL': ApiErrorCode.roomFull,
        'RATE_LIMITED': ApiErrorCode.rateLimited,
        'LIVEKIT_UNAVAILABLE': ApiErrorCode.livekitUnavailable,
        'INTERNAL_ERROR': ApiErrorCode.internalError,
      };

      for (final entry in cases.entries) {
        final ex = TuoMengApiClient.parseErrorResponse(
          400,
          <String, dynamic>{
            'error': <String, dynamic>{
              'code': entry.key,
              'message': '测试错误 ${entry.key}',
              'retryable': entry.key == 'LIVEKIT_UNAVAILABLE',
            },
          },
        );
        expect(ex.code, entry.value);
        expect(ex.displayMessage, '测试错误 ${entry.key}');
      }
    });

    test('createRoom, joinRoom, renewSession and host actions follow wire contract', () async {
      final seenRequests = <String>[];
      final mockHttp = MockClient((request) async {
        http.Response jsonResp(Object payload, int status) => http.Response.bytes(
              utf8.encode(jsonEncode(payload)),
              status,
              headers: const <String, String>{
                'content-type': 'application/json; charset=utf-8',
              },
            );
        seenRequests.add('${request.method} ${request.url.path}');
        if (request.url.path == '/api/v1/rooms' && request.method == 'POST') {
          expect(request.headers['X-Create-Secret'], 'secret-123');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['nickname'], '房主甲');
          return jsonResp(
            <String, Object?>{
              'roomId': 'rm_001',
              'roomName': '周五开黑',
              'inviteCode': 'TM-1111-2222',
              'inviteLink': 'tuomeng://join?server=http%3A%2F%2F127.0.0.1%3A8780&code=TM-1111-2222',
              'participantId': 'p_host',
              'nickname': '房主甲',
              'role': 'host',
              'isLocked': false,
              'isHostMuted': false,
              'sessionToken': 'tok_host',
              'sessionExpiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_tok_host',
              'serverVersion': '0.1.0',
            },
            201,
          );
        }
        if (request.url.path == '/api/v1/rooms/join' && request.method == 'POST') {
          return jsonResp(
            <String, Object?>{
              'error': <String, Object?>{
                'code': 'ROOM_LOCKED',
                'message': '房间已被锁定',
                'retryable': false,
              },
            },
            403,
          );
        }
        if (request.url.path == '/api/v1/sessions/renew' && request.method == 'POST') {
          expect(request.headers['Authorization'], 'Bearer tok_host');
          return jsonResp(
            <String, Object?>{
              'roomId': 'rm_001',
              'roomName': '周五开黑',
              'participantId': 'p_host',
              'role': 'host',
              'isLocked': true,
              'isHostMuted': false,
              'sessionToken': 'tok_host_2',
              'sessionExpiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
              'livekitUrl': 'ws://127.0.0.1:7880',
              'livekitToken': 'lk_tok_host_2',
            },
            200,
          );
        }
        return jsonResp(const <String, Object?>{}, 404);
      });

      final client = TuoMengApiClient(httpClient: mockHttp);
      final created = await client.createRoom(
        serverUrl: 'http://127.0.0.1:8780',
        nickname: '房主甲',
        clientId: 'client-a',
        roomName: '周五开黑',
        createSecret: 'secret-123',
      );
      expect(created.roomId, 'rm_001');
      expect(created.isHost, isTrue);
      expect(created.inviteCode, 'TM-1111-2222');

      await expectLater(
        () => client.joinRoom(
          serverUrl: 'http://127.0.0.1:8780',
          inviteCode: 'TM-1111-2222',
          nickname: '队友乙',
          clientId: 'client-b',
        ),
        throwsA(
          isA<ApiException>().having((e) => e.code, 'code', ApiErrorCode.roomLocked),
        ),
      );

      final renewed = await client.renewSession(
        serverUrl: 'http://127.0.0.1:8780',
        sessionToken: 'tok_host',
        fallbackNickname: '房主甲',
      );
      expect(renewed.sessionToken, 'tok_host_2');
      expect(renewed.isLocked, isTrue);
      expect(seenRequests, <String>[
        'POST /api/v1/rooms',
        'POST /api/v1/rooms/join',
        'POST /api/v1/sessions/renew',
      ]);
    });
  });
}
