import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/channel_mentions.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  SpaceDetail detail(
    int cursor,
    int mention, {
    bool allowed = true,
    String self = 'member',
  }) => SpaceDetail({
    'selfId': self,
    'role': 'member',
    'members': [],
    'channels': [
      {
        'id': 'text',
        'name': '闲聊',
        'kind': 'text',
        'latestMessageId': cursor,
        'latestMentionId': mention,
        'allowed': allowed,
      },
      {
        'id': 'voice',
        'name': '频道',
        'kind': 'voice',
        'latestMessageId': cursor,
        'latestMentionId': cursor,
      },
    ],
  });
  test(
    'first load, duplicate polls, revoked permissions and account switches never replay a mention',
    () {
      final mentions = ChannelMentions();
      expect(mentions.receive('a', detail(10, 8)), isNull);
      expect(mentions.receive('a', detail(12, 8)), isNull);
      expect(mentions.receive('a', detail(15, 14))?.id, 'text');
      expect(mentions.receive('a', detail(15, 14)), isNull);
      expect(mentions.receive('a', detail(17, 17, allowed: false)), isNull);
      expect(mentions.receive('a', detail(19, 18)), isNull);
      expect(mentions.receive('a', detail(20, 20, self: 'other')), isNull);
      expect(mentions.receive('b', detail(25, 25, self: 'other')), isNull);
      expect(mentions.receive('b', detail(26, 26, self: 'other'))?.id, 'text');
      mentions.clear();
      expect(mentions.receive('b', detail(29, 29, self: 'other')), isNull);
    },
  );
  test(
    'ambiguous display names generate a targeted tag and exclude partial matches',
    () {
      final one = SpaceMember({'id': 'a11111111', 'nickname': '阿明'});
      final two = SpaceMember({'id': 'a22222222', 'nickname': '阿明'});
      final names = {one.id: one, two.id: two};
      expect(mentionTag(one, names.values), '@阿明#11111111');
      expect(mentionsMe('@阿明', one.id, names), isFalse);
      expect(mentionsMe(' @阿明#11111111，继续吗', one.id, names), isTrue);
      expect(mentionsMe(' @阿明#11111111，继续吗', two.id, names), isFalse);
      names.remove(two.id);
      expect(mentionsMe('@阿明茗', one.id, names), isFalse);
      expect(mentionsMe('email@阿明', one.id, names), isFalse);
      expect(mentionsMe('集合，@阿明', one.id, names), isTrue);
    },
  );
  testWidgets('OS notices never receive account or message content', (
    tester,
  ) async {
    for (final (platform, name) in [
      (TargetPlatform.android, 'io.github.minecraftzb.tuomeng/platform'),
      (TargetPlatform.windows, 'tuomeng/windows_shell'),
    ]) {
      final channel = MethodChannel(name);
      final events = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        events.add(call);
        return true;
      });
      debugDefaultTargetPlatformOverride = platform;
      try {
        expect(await sendSystemMention(), isTrue);
        expect(events.single.method, 'mention');
        expect(events.single.arguments, isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
      }
    }
  });
}
