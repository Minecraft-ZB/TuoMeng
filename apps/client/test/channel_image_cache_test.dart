import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/features/room/attachment_view.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/channel_chat.dart';

class _Chat extends Fake implements SpaceClient {
  @override
  final String id = 'space';
  @override
  String get service => 'example';
  @override
  String imageScope(String account, String channel) =>
      (account == 'account' ? 'a' : 'b') * 64;
  int downloads = 0;
  bool denied = false;
  Completer<void>? paused;
  final image = base64Decode(
    'R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==',
  );
  @override
  Future<Uint8List> download(String channel, SharedFile file) async {
    downloads++;
    await paused?.future;
    return image;
  }

  @override
  Future<HistoryPage> history(String channel, {int? before, int? after}) async {
    if (denied) {
      throw const ApiException(
        code: ApiErrorCode.unauthorized,
        statusCode: 403,
        message: 'denied',
      );
    }
    return HistoryPage({
      'messages': [
        if (after == null)
          for (int i = 0; i < 80; i++)
            <String, dynamic>{
              'id': i,
              'userId': 'author',
              'nickname': 'Author',
              'createdAt': '2026-12-31T00:00:00Z',
              'text': 'Line $i',
              if (i == 79)
                'attachment': <String, dynamic>{
                  'id': 'picture',
                  'name': 'photo.gif',
                  'sizeBytes': image.length,
                  'mimeType': 'image/gif',
                },
            },
      ],
    });
  }
}

void main() {
  final thumb = find.byKey(const ValueKey('inline-picture'));
  late _Chat client;
  setUp(() => client = _Chat());
  Future<void> mount(WidgetTester tester, {String user = 'account'}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChannelChat(
            key: ValueKey(user),
            client: client,
            channel: 'text',
            self: user,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 100; i++) {
      await tester.pump();
      if (thumb.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    final list = tester.widget<ListView>(
      find.byKey(const Key('channel_history')),
    );
    expect(
      thumb,
      findsOneWidget,
      reason:
          'position=${list.controller!.offset} downloads=${client.downloads} tile=${find.text("Line 79").evaluate().length}',
    );
  }

  Future<void> scroll(WidgetTester tester, double offset) async {
    tester
        .widget<ListView>(find.byKey(const Key('channel_history')))
        .controller!
        .jumpTo(offset);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
  }

  testWidgets(
    'a new page uses a persisted local thumbnail only for the same account',
    (tester) async {
      final folder = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('tm-thumbs-'),
      ))!;
      const provider = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(provider, (call) async => folder.path);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(provider, null);
        if (folder.existsSync()) folder.deleteSync(recursive: true);
      });
      await mount(tester);
      await settle(tester);
      expect(client.downloads, 1);
      Future<void> waitForCache() async {
        for (int i = 0; i < 100; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (folder
              .listSync(recursive: true)
              .whereType<File>()
              .any((f) => f.path.endsWith('.png'))) {
            return;
          }
        }
        fail('no local thumbnail');
      }

      await waitForCache();
      await tester.pumpWidget(const SizedBox());
      await mount(tester);
      await settle(tester);
      expect(client.downloads, 1);
      await mount(tester, user: 'other');
      await settle(tester);
      expect(client.downloads, 2);
      client.denied = true;
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(thumb, findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('a recycled tile shares one in-flight transfer', (tester) async {
    client.paused = Completer<void>();
    await mount(tester);
    for (int i = 0; i < 60 && client.downloads == 0; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump();
    }
    expect(client.downloads, 1);
    await scroll(tester, 1400);
    await scroll(tester, 0);
    expect(client.downloads, 1);
    client.paused!.complete();
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'scroll recycling never downloads or re-decodes a loaded thumbnail',
    (tester) async {
      await mount(tester);
      await settle(tester);
      final first = tester.getSize(thumb);
      expect(find.byType(SharedFileTile), findsOneWidget);
      for (int i = 0; i < 5; i++) {
        await scroll(tester, 1400);
        expect(thumb, findsNothing);
        await scroll(tester, 0);
        expect(thumb, findsOneWidget);
        expect(tester.getSize(thumb), first);
        expect(
          tester
              .widget<ListView>(find.byKey(const Key('channel_history')))
              .controller!
              .offset,
          0,
        );
      }
      expect(client.downloads, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
