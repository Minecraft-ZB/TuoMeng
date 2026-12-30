import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/portraits.dart';
import 'package:tuomeng/features/home/profile_editor.dart';

void main() {
  const endpoint = 'https://voice.example.com';
  test(
    'portrait reads are scoped to login, membership and picture version',
    () async {
      final seen = <String>[];
      final api = TuoMengApiClient(
        httpClient: MockClient((request) async {
          seen.add(
            '${request.headers['authorization']} ${request.url.path}?${request.url.query}',
          );
          return http.Response.bytes([seen.length], 200);
        }),
      );
      final phone = PortraitBook(api, endpoint, 'device1');
      final pc = PortraitBook(api, endpoint, 'device2');
      expect(phone.get(null), isNull);
      final a = phone.get('v1', space: 'team', member: 'user')!;
      expect(a, equals(phone.get('v1', space: 'team', member: 'user')));
      await Future.wait([a.load(), a.load()]);
      await phone.get('v2', space: 'team', member: 'user')!.load();
      await phone.get('v1', space: 'team')!.load();
      await pc.get('v1', space: 'team', member: 'user')!.load();
      await pc.get('v1')!.load();
      expect(seen, [
        'Bearer device1 /api/v1/spaces/team/members/user/avatar?v=v1',
        'Bearer device1 /api/v1/spaces/team/members/user/avatar?v=v2',
        'Bearer device1 /api/v1/spaces/team/avatar?v=v1',
        'Bearer device2 /api/v1/spaces/team/members/user/avatar?v=v1',
        'Bearer device2 /api/v1/auth/avatar?v=v1',
      ]);
    },
  );

  test(
    'an interrupted request can be retried, uploads are binary and removal is explicit',
    () async {
      final calls = <String>[];
      final api = TuoMengApiClient(
        httpClient: MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          if (calls.length == 1) return http.Response('{}', 403);
          if (request.method == 'GET') return http.Response.bytes([1, 2], 200);
          if (request.url.path.endsWith('/clear')) {
            return http.Response('{"avatarVersion":null}', 200);
          }
          expect(request.bodyBytes, [2, 3, 4]);
          return http.Response('{"avatarVersion":"saved"}', 200);
        }),
      );
      final photos = PortraitBook(api, endpoint, 'client');
      final item = photos.get('b')!;
      await expectLater(item.load(), throwsA(anything));
      expect(await item.load(), [1, 2]);
      expect(await photos.store(Uint8List.fromList([2, 3, 4])), 'saved');
      expect(await photos.store(null, space: 'a'), isNull);
      expect(calls.last, 'POST /api/v1/spaces/a/avatar/clear');
    },
  );

  for (final server in [false, true]) {
    testWidgets(
      'small phone editor keeps an uploaded picture when a name needs retry (server: $server)',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(320, 568);
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final names = <String>[];
        var uploads = 0;
        final photo = base64Decode(
          'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==',
        );
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showDialog<bool>(
                    context: context,
                    builder: (_) => ProfileEditor(
                      server: server,
                      name: '小月',
                      photo: null,
                      pick: () async => photo,
                      savePhoto: (img) async {
                        expect(img, photo);
                        uploads++;
                      },
                      saveName: (n) async {
                        names.add(n);
                        if (names.length == 1) {
                          throw const FormatException('重试名称');
                        }
                      },
                    ),
                  ),
                  child: const Text('edit'),
                ),
              ),
            ),
          ),
        );
        await t.tap(find.text('edit'));
        await t.pumpAndSettle();
        final field = find.byKey(
          Key(server ? 'server_name_field' : 'rename_field'),
        );
        await t.enterText(field, '新名字');
        await t.tap(find.byKey(const Key('select_photo')));
        for (
          int i = 0;
          i < 20 && find.textContaining('已选').evaluate().isEmpty;
          i++
        ) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await t.pump();
        }
        expect(uploads, 0);
        expect(find.textContaining('已选'), findsOneWidget);
        await t.tap(find.byKey(const Key('save_profile')));
        await t.pumpAndSettle();
        expect(find.textContaining('重试名称'), findsOneWidget);
        await t.tap(find.byKey(const Key('save_profile')));
        await t.pumpAndSettle();
        expect(names, ['新名字', '新名字']);
        expect(uploads, 1);
        expect(find.byType(ProfileEditor), findsNothing);
        expect(t.takeException(), isNull);
      },
    );
  }
}
