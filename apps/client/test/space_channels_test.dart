import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/channel_chat.dart';

class _Api extends Fake implements TuoMengApiClient {
  final replies = Queue<FutureOr<SpaceJson> Function()>();
  final paths = <String>[];
  final bodies = <Map<String, Object?>?>[];

  @override
  Future<SpaceJson> lobby(
    String serverUrl,
    String path, {
    String? token,
    String? createSecret,
    Map<String, Object?>? body,
  }) async {
    paths.add(path);
    bodies.add(body);
    return replies.removeFirst()();
  }
}

SpaceJson _message(int id) => {
  'id': id,
  'userId': 'u',
  'nickname': '小满',
  'text': '消息$id',
  'createdAt': '2026-12-30T08:00:00Z',
};

SpaceJson _page(List<int> ids, {bool more = false}) => {
  'messages': ids.map(_message).toList(),
  'hasMore': more,
};

Finder _text(int id) => find.byWidgetPredicate(
  (widget) => widget is SelectableText && widget.data == '消息$id',
);

void main() {
  const path = 'spaces/my%20space/channels/team%2F1/messages';
  late _Api api;
  late SpaceClient client;
  setUp(() {
    api = _Api();
    client = SpaceClient(
      api,
      'https://example.invalid',
      'test',
      'my space',
      '好友',
    );
  });

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 290,
            child: ChannelChat(client: client, channel: 'team/1'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'history pages backwards and polls forwards without duplicate rows',
    (tester) async {
      api.replies.addAll([
        () => _page([3, 4], more: true),
        () => _page([1, 2]),
        () => _page([4, 5]),
      ]);
      await mount(tester);
      expect(_text(3), findsOneWidget);
      expect(_text(4), findsOneWidget);
      await tester.tap(find.text('加载更早的消息'));
      await tester.pumpAndSettle();
      expect(find.text('加载更早的消息'), findsNothing);
      expect(
        tester.getTopLeft(_text(1)).dy,
        lessThan(tester.getTopLeft(_text(4)).dy),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      for (var i = 1; i <= 5; i++) {
        expect(_text(i), findsOneWidget);
      }
      expect(api.paths, [
        '$path?limit=50',
        '$path?limit=50&before=3',
        '$path?limit=50&after=4',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a local send does not skip a concurrent earlier message', (
    tester,
  ) async {
    api.replies.addAll([
      () => _page([10]),
      () => _message(12),
      () => _page([11, 12]),
    ]);
    await mount(tester);
    await tester.enterText(find.byKey(const Key('chat_input_field')), ' 消息12 ');
    await tester.tap(find.byKey(const Key('chat_send_button')));
    await tester.pumpAndSettle();
    expect(api.paths[1], path);
    expect(api.bodies[1], {'text': ' 消息12 '});
    expect(api.paths.last, '$path?limit=50&after=10');
    expect(_text(11), findsOneWidget);
    expect(_text(12), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'revocation clears messages, stops polling and discards an older in-flight page',
    (tester) async {
      final older = Completer<SpaceJson>();
      api.replies.addAll([
        () => _page([2], more: true),
        () => older.future,
        () => throw const ApiException(
          code: ApiErrorCode.unauthorized,
          statusCode: 403,
          message: 'denied',
        ),
      ]);
      await mount(tester);
      expect(_text(2), findsOneWidget);
      await tester.tap(find.text('加载更早的消息'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(_text(2), findsNothing);
      expect(find.text('已停止同步'), findsOneWidget);
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      older.complete(_page([1]));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(_text(1), findsNothing);
      expect(api.paths, hasLength(3));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('text mute keeps history readable and hides send actions', (
    tester,
  ) async {
    api.replies.addAll([
      () => _page([9]),
      () => {..._page([]), 'textMuted': true},
      () => {..._page([]), 'textMuted': false},
    ]);
    await mount(tester);
    final input = find.byKey(const Key('chat_input_field'));
    await tester.enterText(input, '草稿');
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(_text(9), findsOneWidget);
    expect(find.byKey(const Key('chat_input_field')), findsNothing);
    expect(find.byKey(const Key('chat_send_button')), findsNothing);
    expect(find.textContaining('已被文字禁言'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(input, findsOneWidget);
    expect(find.text('草稿'), findsOneWidget);
    expect(find.byKey(const Key('chat_send_button')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'channel deletion requires explicit confirmation and roles stay separate',
    () async {
      SpaceJson detail() => {
        'selfId': 'me',
        'role': 'admin',
        'channels': [],
        'members': [
          for (final role in ['owner', 'admin', 'member'])
            {'nickname': role, 'role': role, 'id': role},
        ],
      };
      api.replies.addAll([detail, detail, detail, detail]);
      final state = await client.channel('delete', channelId: 'old');
      await client.channel('delete', channelId: 'old', confirmHistory: true);
      await client.member('member', 'textMute', enabled: false);
      await client.member('member', 'move', channelId: 'new');
      expect(api.paths, [
        'spaces/my%20space/channels',
        'spaces/my%20space/channels',
        'spaces/my%20space/members',
        'spaces/my%20space/members',
      ]);
      expect(api.bodies, [
        {'action': 'delete', 'channelId': 'old'},
        {'action': 'delete', 'channelId': 'old', 'confirmHistory': true},
        {'action': 'textMute', 'userId': 'member', 'enabled': false},
        {'action': 'move', 'userId': 'member', 'channelId': 'new'},
      ]);
      expect(state.members.where(state.mayManage).map((m) => m.id), ['member']);
    },
  );
}
