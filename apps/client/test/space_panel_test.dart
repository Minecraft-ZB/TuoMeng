import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/space_panel.dart';

class _SpaceApi extends TuoMengApiClient {
  int? mention;
  String role = 'owner';
  bool unlocked = false, denied = false;
  bool teamIsText = false;
  final history = <String>[];
  final actions = <Map<String, Object?>>[];
  String? deleted;
  @override
  Future<SpaceJson> lobby(
    String serverUrl,
    String path, {
    String? token,
    String? createSecret,
    Map<String, Object?>? body,
  }) async {
    if (path.contains('/messages')) {
      final channel = path.split('/')[3];
      history.add(channel);
      return {
        'messages': [
          {
            'id': 1,
            'nickname': '小雨',
            'userId': 'friend',
            'text': '$channel 的消息',
            'createdAt': '2025-01-02T03:04:05Z',
          },
        ],
      };
    }
    if (body != null) {
      actions.add(body);
      if (path.endsWith('/delete')) {
        deleted = body['confirmName'] as String;
        return {'ok': true};
      }
      if (body['action'] == 'unlock') {
        if (body['password'] != '测试口令') {
          throw const ApiException(
            code: ApiErrorCode.invalidInput,
            message: '频道密码不正确',
            statusCode: 403,
          );
        }
        unlocked = true;
      }
    }
    return {
      'name': '青柠小队',
      'role': role,
      'selfId': 'me',
      'totalMembers': 4,
      'roles': ['队长', '后勤'],
      if (role == 'owner') 'joinId': 'TS-EXAMPLE',
      'channels': [
        {'id': 'default', 'name': '语音大厅', 'kind': 'voice', 'isDefault': true},
        {'id': 'chat', 'name': '闲聊', 'kind': 'text'},
        if(mention!=null){
          'id':'news','name':'这是一个名字特别长的提醒频道','kind':'text',
          'unread':100,'latestMessageId':mention,'latestMentionId':mention,
        },
        {'id': 'staff', 'name': '管理员频道', 'allowed': false},
        {
          'id': 'team',
          'name': '战术室',
          if (teamIsText) 'kind': 'text',
          'locked': true,
          'unlocked': unlocked,
          'allowed': !denied,
        },
      ],
      'members': [
        {'id': 'me', 'nickname': '我自己', 'role': role},
        {
          'id': 'friend',
          'nickname': '小雨',
          'role': 'member',
          'roles': ['后勤'],
        },
        {'id': 'blocked', 'nickname': '黑名单', 'blocked': true},
      ],
      'formerMembers': [
        {'id': 'old', 'nickname': '离开的人'},
      ],
    };
  }
}

class _Call extends Fake with ChangeNotifier implements VoiceRoomController {
  @override
  RoomConnectionPhase get connectionPhase => RoomConnectionPhase.connected;

  @override
  int get callGeneration => 1;
  @override
  List<RoomMemberView> get members => const [];
  @override
  bool get isInRoom => true;
  @override
  bool isDeafened = false;
  @override
  bool isManualMuted = true;
  @override
  bool isHostMuted = false;
  @override
  bool get isMicActivelyPublishing =>
      !isHostMuted && !isManualMuted && !isDeafened;
  @override
  Future<void> toggleMute() async {
    isManualMuted = !isManualMuted;
    notifyListeners();
  }

  @override
  Future<void> toggleDeafen() async {
    isDeafened = !isDeafened;
    notifyListeners();
  }
}

void main() {
  late _SpaceApi api;
  late SpaceClient client;
  setUp(() {
    api = _SpaceApi();
    client = SpaceClient(
      api,
      'https://example.invalid',
      'dummy',
      'example',
      '青柠小队',
    );
  });
  Future<void> mount(
    WidgetTester tester, {
    double width = 1160,
    double height = 720,
    _Call? call,
  }) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: SpacePanelView(
          client: client,
          call: call,
          current: call == null ? null : 'default',
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target.first);
    await t.tap(target.first);
    await t.pumpAndSettle();
  }

  final submit = find.byKey(const Key('space_editor_submit'));
  testWidgets('mobile counters stay visible and new mention opens the right channel once',(tester)async{
    api.mention=5;
    await mount(tester,width:320,height:568);
    expect(find.textContaining('提到了你'),findsNothing);
    expect(tester.widget<Badge>(find.byKey(const Key('channel_drawer_badge'))).isLabelVisible,isTrue);
    await tap(tester,find.byTooltip('频道列表'));
    final badge=find.byKey(const Key('unread_news'));
    expect(badge,findsOneWidget);
    expect(find.text('99+'),findsOneWidget);
    expect(tester.getRect(badge).right,lessThan(320));
    expect(tester.takeException(),isNull);
    await tester.tapAt(const Offset(309,260));
    await tester.pumpAndSettle();
    api.mention=6;
    await tester.pump(const Duration(seconds:4));
    await tester.pumpAndSettle();
    expect(find.textContaining('提到了你'),findsOneWidget);
    await tap(tester,find.text('查看'));
    expect(api.history.last,'news');
    await tester.pump(const Duration(seconds:4));
    await tester.pumpAndSettle();
    expect(find.textContaining('提到了你'),findsNothing);
  });
  testWidgets(
    'in-call mic and headphones are reachable on a compact screen without opening a voice channel',
    (tester) async {
      final call = _Call();
      await mount(tester, width: 320, height: 568, call: call);
      expect(find.byTooltip('返回通话'), findsOneWidget);
      final mute = find.byKey(const Key('space_call_mute'));
      final deaf = find.byKey(const Key('space_call_deafen'));
      await tap(tester, mute);
      expect(call.isManualMuted, isFalse);
      await tap(tester, deaf);
      expect(call.isDeafened, isTrue);
      expect(tester.widget<IconButton>(mute).onPressed, isNull);
      call.isHostMuted = true;
      await tap(tester, deaf);
      expect(call.isDeafened, isFalse);
      expect(tester.widget<IconButton>(mute).onPressed, isNull);
      expect(find.text('正在同步成员'), findsOneWidget);
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      expect(api.history, isEmpty);
      expect(api.actions, isEmpty);
    },
  );
  testWidgets('former member can only be blocked, not promoted or moved',(tester) async {
    await mount(tester);
    await tap(tester,find.byTooltip('成员与来访记录'));
    await tap(tester,find.text('已离开 · 1'));
    await tap(tester,find.byTooltip('管理 离开的人'));
    expect(find.text('设为管理员'),findsNothing);
    expect(find.text('转让房主'),findsNothing);
    expect(find.text('移出服务器'),findsNothing);
    await tap(tester,find.text('拉黑此账号'));
    expect(api.actions,isEmpty);
    await tap(tester,find.text('拉黑'));
    expect(api.actions.single,containsPair('userId','old'));
    expect(api.actions.single,containsPair('action','block'));
    expect(api.actions.single,containsPair('enabled',true));
  });
  testWidgets('timed mute uses a duration, ownership needs exact name',(tester) async {
    await mount(tester);
    await tap(tester,find.byTooltip('管理 小雨'));
    await tap(tester,find.text('文字禁言 15 分钟'));
    expect(api.actions.single,containsPair('action','textMute'));
    expect(api.actions.single,containsPair('minutes',15));
    await tap(tester,find.byTooltip('管理 小雨'));
    await tap(tester,find.text('转让房主'));
    final name=find.byKey(const Key('ownership_name'));
    await tester.enterText(name,'错误名称');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(submit).onPressed,isNull);
    await tester.enterText(name,'青柠小队');
    await tester.pumpAndSettle();
    await tap(tester,submit);
    expect(api.actions.last,containsPair('action','transferOwner'));
    expect(api.actions.last,containsPair('confirmName','青柠小队'));
  });
  testWidgets(
    'desktop defaults to text, TS ID and cumulative count, history visible to managers',
    (tester) async {
      await mount(tester);
      expect(find.text('TS-EXAMPLE'), findsOneWidget);
      expect(find.text('累计 4 人来过'), findsOneWidget);
      expect(find.text('chat 的消息'), findsOneWidget);
      expect(find.text('离开的人'), findsNothing);
      expect(find.byKey(const Key('space_voice_join')), findsNothing);
      await tap(tester, find.byTooltip('成员与来访记录'));
      await tap(tester, find.text('已离开 · 1'));
      expect(find.text('离开的人'), findsOneWidget);
      await tap(tester, find.byKey(const Key('space_channel_default')));
      expect(find.text('还没有人加入'), findsOneWidget);
      expect(api.history, isNot(contains('default')));
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      expect(find.byKey(const Key('space_voice_join')), findsOneWidget);
      expect(api.actions, isEmpty);
    },
  );
  testWidgets(
    'locked text cannot load history before authorization or after revocation',
    (tester) async {
      api.role = 'member';
      api.teamIsText = true;
      await mount(tester);
      expect(find.text('TS-EXAMPLE'), findsNothing);
      expect(find.byTooltip('成员与来访记录'), findsNothing);
      expect(find.byTooltip('调整频道'), findsNothing);
      await tap(tester, find.byKey(const Key('space_channel_staff')));
      expect(find.text('你的身份不能进入这个频道'), findsOneWidget);
      expect(api.history, isNot(contains('staff')));
      await tap(tester, find.byKey(const Key('space_channel_team')));
      final input = find.byKey(const Key('space_password'));
      await tester.enterText(input, '错误');
      await tap(tester, submit);
      expect(find.text('频道密码不正确'), findsOneWidget);
      expect(api.history, isNot(contains('team')));
      await tester.enterText(input, '测试口令');
      await tap(tester, submit);
      expect(find.text('team 的消息'), findsOneWidget);
      api.denied = true;
      await tester.pump(const Duration(seconds: 7));
      await tester.pumpAndSettle();
      expect(find.text('team 的消息'), findsNothing);
      expect(find.text('你的身份不能进入这个频道'), findsOneWidget);
    },
  );
  testWidgets(
    'phone drawers preview a voice channel with no message history or input',
    (tester) async {
      await mount(tester, width: 320, height: 568);
      await tap(tester, find.byTooltip('频道列表'));
      await tap(tester, find.byKey(const Key('space_channel_default')));
      expect(find.text('还没有人加入'), findsOneWidget);
      expect(api.history, isNot(contains('default')));
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      expect(
        tester.getSize(find.byKey(const Key('space_voice_join'))).height,
        greaterThanOrEqualTo(48),
      );
      await tap(tester, find.byTooltip('成员与权限'));
      expect(find.text('累计 4 人来过'), findsOneWidget);
      expect(api.actions, isEmpty);
    },
  );
  testWidgets(
    'new text channel form sends type, password and audience, old voice channel is unchanged',
    (tester) async {
      await mount(tester);
      await tap(tester, find.byTooltip('新建文字频道'));
      await tester.enterText(find.byKey(const Key('space_channel_name')), '公告');
      await tester.enterText(find.byKey(const Key('space_password')), '仅测试');
      await tap(tester, find.byKey(const ValueKey('谁可以发消息')));
      await tap(tester, find.text('管理员和房主').last);
      await tap(tester, submit);
      expect(api.actions.single, containsPair('kind', 'text'));
      expect(api.actions.single, containsPair('password', '仅测试'));
      expect(api.actions.single, containsPair('writeAccess', 'admin'));
      expect(api.actions.single, containsPair('access', 'member'));
      expect(api.actions.single, containsPair('name', '公告'));
    },
  );
  testWidgets(
    'only exact name enables deleting a space, cancel never calls server',
    (tester) async {
      await mount(tester);
      await tap(tester, find.byTooltip('服务器菜单'));
      await tap(tester, find.text('删除服务器'));
      expect(find.textContaining('加入 ID  TS-EXAMPLE'), findsOneWidget);
      final name = find.byKey(const Key('space_delete_name'));
      await tester.enterText(name, '青柠小队 ');
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.enterText(name, '青柠小队');
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      await tap(tester, find.text('取消'));
      expect(api.deleted, isNull);
    },
  );

  testWidgets(
    'server rules are separate from channel settings and support assigning an existing identity',
    (tester) async {
      await mount(tester);
      await tap(tester, find.byTooltip('服务器菜单'));
      await tap(tester, find.text('服务器设置与身份'));
      await tester.enterText(find.byKey(const Key('space_password')), '测试口令');
      await tap(tester, find.byKey(const ValueKey('谁可以查看并分享加入 ID')));
      await tap(tester, find.text('管理员和房主').last);
      await tester.enterText(find.byKey(const ValueKey('role-name-0')), '新朋友');
      await tap(tester, find.text('添加'));
      for(final role in ['嘉宾','策划']){
        final field=find.descendant(of:find.byKey(const ValueKey('role-name-0')),matching:find.byType(EditableText));
        expect(tester.widget<EditableText>(field).focusNode.hasFocus,isTrue);
        tester.testTextInput.enterText(role);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(tester.widget<EditableText>(field).controller.text,isEmpty);
      }
      await tap(tester, submit);
      expect(api.actions.single, containsPair('roles', ['队长', '后勤', '新朋友','嘉宾','策划']));
      expect(api.actions.single, containsPair('password', '测试口令'));
      expect(api.actions.single, containsPair('inviteRole', 'admin'));
      await tap(tester, find.byTooltip('管理 小雨'));
      await tap(tester, find.text('分配身份'));
      await tap(tester, find.widgetWithText(FilterChip, '队长'));
      await tap(tester, submit);
      expect(api.actions.last, containsPair('roles', ['后勤', '队长']));
      expect(api.actions.last, containsPair('userId', 'friend'));
      expect(api.actions.last, containsPair('action', 'roles'));
    },
  );

  testWidgets('cancelled password and denied destination keep the old call', (
    tester,
  ) async {
    api.role = 'member';
    final detail = await client.detail();
    final locked = detail.channels.firstWhere((c) => c.id == 'team');
    final denied = detail.channels.firstWhere((c) => c.id == 'staff');
    bool? accepted;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                for (final channel in [locked, denied])
                  TextButton(
                    onPressed: () async {
                      accepted = await authorizeVoiceChannel(
                        context,
                        client,
                        channel,
                      );
                    },
                    child: Text(channel.name),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tap(tester, find.text('战术室'));
    await tap(tester, find.text('取消'));
    expect(accepted, isFalse);
    accepted = null;
    await tap(tester, find.text('管理员频道'));
    expect(accepted, isFalse);
    expect(api.actions, isEmpty);
  });

  testWidgets(
    'revoking a role while viewing a manager roster removes former members',
    (tester) async {
      api.role = 'admin';
      await mount(tester);
      await tap(tester, find.byTooltip('成员与来访记录'));
      await tap(tester, find.text('已离开 · 1'));
      expect(find.text('离开的人'), findsOneWidget);
      api.role = 'member';
      await tester.pump(const Duration(seconds: 7));
      await tester.pumpAndSettle();
      expect(find.byTooltip('成员与来访记录'), findsNothing);
      expect(find.text('离开的人'), findsNothing);
      expect(find.text('成员 2'), findsOneWidget);
    },
  );
  for (final mobile in [false, true]) {
    testWidgets(
      'single tap previews voice, double tap joins once, protected channels still require access (mobile=$mobile)',
      (t) async {
        final requests = <String>[];
        t.view.physicalSize = mobile
            ? const Size(360, 740)
            : const Size(1160, 720);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        await t.pumpWidget(
          MaterialApp(
            home: SpacePanelView(
              client: client,
              onJoin: (id) async {
                requests.add(id);
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        Future<void> choose(String id, {bool twice = true}) async {
          if (mobile) await tap(t, find.byTooltip('频道列表'));
          final row = find.byKey(Key('space_channel_$id'));
          await t.ensureVisible(row);
          await t.pumpAndSettle();
          await t.tap(row);
          if (twice) {
            await t.pump(const Duration(milliseconds: 75));
            await t.tap(row);
          }
          await t.pump(const Duration(milliseconds: 350));
          await t.pumpAndSettle();
        }

        await choose('default', twice: false);
        expect(requests, isEmpty);
        expect(find.text('还没有人加入'), findsOneWidget);
        expect(api.history, isNot(contains('default')));
        expect(find.byKey(const Key('chat_input_field')), findsNothing);
        await choose('default');
        expect(requests, ['default']);
        await choose('staff');
        expect(requests, ['default']);
        expect(api.history, isNot(contains('staff')));
        await choose('team');
        expect(find.byKey(const Key('space_password')), findsOneWidget);
        await tap(t, find.text('取消'));
        expect(requests, ['default']);
        expect(api.history, isNot(contains('team')));
        await choose('team');
        await t.enterText(find.byKey(const Key('space_password')), '测试口令');
        await tap(t, submit);
        expect(requests, ['default', 'team']);
        expect(api.history, isNot(contains('team')));
        await choose('chat', twice: false);
        expect(requests, ['default', 'team']);
        expect(find.text('chat 的消息'), findsOneWidget);
      },
    );
  }
}
