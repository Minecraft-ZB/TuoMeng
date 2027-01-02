import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/portraits.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/screen_share.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/dream_ui.dart';
import 'package:tuomeng/features/room/channel_chat.dart';
import 'package:tuomeng/features/room/latency.dart';
import 'package:tuomeng/features/room/space_panel.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Chat extends Fake implements SpaceClient {
  _Chat({this.empty = false, this.paged = false});
  final bool empty, paged;
  @override
  String imageScope(String account, String channel) => '$account/$channel';
  @override
  Portrait? portrait(SpaceMember? member) => null;
  @override
  String get id => 'team';
  @override
  String get name => '小队';
  @override
  Future<HistoryPage> history(String channel, {int? before, int? after}) async {
    final first = DateTime(2026, 2, 1, 23, 57);
    final rows = [
      ('u1', '小满', 0),
      ('u1', '小满', 1),
      ('u2', '小满', 2),
      ('u2', '小满', 3),
      ('u2', '小满', 8),
      ('u2', '新昵称', 9),
    ];
    return HistoryPage({
      'hasMore': paged && before == null && after == null,
      'messages': [
        for (var i = 0; i < rows.length; i++)
          if (!empty &&
              after == null &&
              (!paged || (before == null ? i > 0 : i == 0)))
            {
              'id': i + 1,
              'userId': rows[i].$1,
              'nickname': rows[i].$2,
              'text': '这是一条消息 $i',
              'createdAt': first
                  .add(Duration(minutes: rows[i].$3))
                  .toIso8601String(),
            },
      ],
    });
  }

  @override
  Future<SpaceDetail> detail() async => SpaceDetail({
    'name': name,
    'selfId': 'me',
    'role': 'owner',
    'totalMembers': 4,
    'channels': [
      {'id': 'chat', 'kind': 'text', 'name': '讨论'},
      {
        'id': 'default',
        'kind': 'voice',
        'name': '语音大厅',
        'isDefault': true,
        'voiceCount': 3,
      },
    ],
    'members': [
      {'id': 'me', 'nickname': '自己', 'role': 'owner'},
      for (final id in ['a', 'b', 'other'])
        {
          'id': id,
          'nickname': '同一个昵称',
          'role': 'member',
          'channelId': 'default',
          'participantId': 'p-$id',
          if (id == 'a') 'deviceKind': 'mobile',
        },
    ],
  });
}

// Exercise the same toolbar geometry as a live, connected call.
class _Sharing extends ScreenShareController {
  @override
  bool get connected => true;
  @override
  bool get canShare => true;
}

class _Call extends Fake with ChangeNotifier implements VoiceRoomController {
  _Call() {
    addTearDown(screenShare.dispose);
  }

  @override
  final ScreenShareController screenShare = _Sharing();

  @override
  RoomConnectionPhase connectionPhase = RoomConnectionPhase.connected;

  @override
  int get callGeneration => 1;
  @override
  final bridge = FallbackPlatformBridge(profileId: 'test');
  @override
  bool get isInRoom => true;
  @override
  bool get isHostMuted => false;
  @override
  bool get isManualMuted => true;
  @override
  bool get isDeafened => false;
  @override
  bool get isMicActivelyPublishing => false;
  @override
  Future<void> toggleMute() async {}
  @override
  Future<void> toggleDeafen() async {}
  @override
  List<RoomMemberView> members = [];
  final gains=<String,double>{};
  @override
  Future<void> setMemberVolume(String participantId,double volume) async {
    gains[participantId]=volume;
  }
  void roster({bool rejoined = false, bool waiting = false}) {
    members = [
      for (final id in ['b', rejoined ? 'replacement' : 'a'])
        RoomMemberView(
          participantId: 'p-$id',
          nickname: '同一个昵称',
          role: 'member',
          isLocal: false,
          isSpeaking: id == 'a',
          isMuted: id == 'b',
          isHostMuted: false,
          isDeafened: false,
          inputMode: VoiceInputMode.vad,
          volume: 1,
          deviceKind: id == 'b' ? 'desktop' : null,
          rttMs: waiting ? null : (id == 'b' ? 42.6 : 0.8),
        ),
    ];
    notifyListeners();
  }
}

void main() {
  testWidgets('phone composer and history stay usable with portrait and landscape keyboards',(t)async{
    t.view.devicePixelRatio=1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetViewInsets);
    t.view.physicalSize=const Size(360,780);
    await t.pumpWidget(MaterialApp(home:Scaffold(body:SpacePanelView(
      client:_Chat(),current:'default',initialChannel:'chat',call:_Call()..roster(),
      dock:(_)=>const SizedBox(height:48),
    ))));
    await t.pumpAndSettle();
    final input=find.byKey(const Key('chat_input_field'));
    final history=find.byKey(const Key('channel_history'));
    expect(t.getSize(history).height,greaterThanOrEqualTo(780*.75));
    await t.enterText(input,'切换方向时保留的草稿');
    for(final (size,insets,minHeight) in [
      (const Size(360,780),310.0,230.0),
      (const Size(844,390),195.0,90.0),
      (const Size(740,360),208.0,55.0)
    ]){
      t.view.physicalSize=size;
      t.view.viewInsets=FakeViewPadding(bottom:insets);
      await t.pumpAndSettle();
      expect(t.takeException(),isNull);
      expect(t.getSize(history).height,greaterThanOrEqualTo(minHeight));
      expect(input.hitTestable(),findsOneWidget);
      expect(find.text('切换方向时保留的草稿'),findsOneWidget);
      expect(t.getRect(input).bottom,lessThanOrEqualTo(size.height-insets));
    }
  });

  testWidgets('missing ping explains compatibility until a report arrives', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 560);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final room = _Call()..roster(waiting: true);
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    final dialog = showVoiceVolume(
      t.element(find.byType(Scaffold)),
      room,
      room.members.first,
    );
    await t.pumpAndSettle();
    expect(find.textContaining('暂未收到延迟数据'), findsOneWidget);
    expect(find.byTooltip(RegExp('仍可正常通话')), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
    room.roster();
    await t.pumpAndSettle();
    expect(find.textContaining('暂未收到延迟数据'), findsNothing);
    expect(find.text('43 ms'), findsOneWidget);
    await t.tap(find.text('完成'));
    await t.pumpAndSettle();
    await dialog;
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'only adjacent posts from the same account, name and day within five minutes share an avatar',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChannelChat(
              client: _Chat(),
              channel: 'chat',
              channelName: '讨论',
              title: '',
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(DreamAvatar), findsNWidgets(5));
      expect(find.text('小满'), findsNWidgets(4));
      expect(find.text('新昵称'), findsOneWidget);
      expect(find.text('23:57'), findsOneWidget);
      expect(find.text('00:00'), findsOneWidget);
      expect(
        t.getTopLeft(find.text('这是一条消息 0')).dx,
        t.getTopLeft(find.text('这是一条消息 1')).dx,
      );
      expect(find.textContaining('长期保存'), findsOneWidget);
      expect(
        find.byKey(const Key('chat_send_button')).hitTestable(),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'welcome appears once on an empty channel and at the actual beginning of history',
    (t) async {
      for (final isEmpty in [true, false]) {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ChannelChat(
                key: ValueKey(isEmpty),
                client: _Chat(empty: isEmpty, paged: !isEmpty),
                channel: 'chat',
                channelName: '茶话间',
                title: '',
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        if (!isEmpty) {
          expect(find.text('欢迎来到 #茶话间'), findsNothing);
          await t.tap(find.text('加载更早的消息'));
          await t.pumpAndSettle();
          expect(find.text('这是一条消息 0'), findsOneWidget);
        }
        expect(find.text('欢迎来到 #茶话间'), findsOneWidget);
        expect(
          find.text('还没有消息，来打个招呼吧'),
          isEmpty ? findsOneWidget : findsNothing,
        );
      }
    },
  );

  testWidgets('compact composer keeps draft when dismissing attachment menu', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 214,
            height: 108,
            child: ChannelChat(client: _Chat(), channel: 'chat', title: ''),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('chat_input_field')), '未发草稿');
    await t.tap(find.byKey(const Key('chat_attach_button')));
    await t.pumpAndSettle();
    expect(find.text('发送图片'), findsOneWidget);
    expect(find.text('发送文件'), findsOneWidget);
    await t.tapAt(const Offset(700, 500));
    await t.pumpAndSettle();
    expect(find.text('未发草稿'), findsOneWidget);
    expect(
      find.byKey(const Key('chat_send_button')).hitTestable(),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'phone voice grid shows devices, opens volume, and never scrolls sideways',
    (t) async {
      t.view.physicalSize = const Size(320, 568);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final call = _Call()..roster();
      await t.pumpWidget(
        MaterialApp(
          home: SpacePanelView(
            client: _Chat(),
            call: call,
            current: 'default',
            dock: (_) => const SizedBox(height: 116),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byKey(const Key('share_stage')).hitTestable(), findsOneWidget);
      final grid = find.byKey(const Key('voice_members'));
      expect(
        t.widget<SingleChildScrollView>(grid).scrollDirection,
        Axis.vertical,
      );
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      final first = find.byKey(const ValueKey('voice_card_p-a'));
      final second = find.byKey(const ValueKey('voice_card_p-b'));
      expect(t.getRect(first).top, t.getRect(second).top);
      expect(first.hitTestable(), findsOneWidget);
      expect(second.hitTestable(), findsOneWidget);
      expect(
        find.descendant(of: first, matching: find.byTooltip('手机端')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: second, matching: find.byTooltip('电脑端')),
        findsOneWidget,
      );
      await t.tap(second);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('room_volume_p-b')), findsOneWidget);
      await t.tap(find.text('完成'));
      await t.pumpAndSettle();
      call.connectionPhase = RoomConnectionPhase.reconnecting;
      call.roster();
      await t.pumpAndSettle();
      expect(find.text('正在重连'), findsOneWidget);
      call.connectionPhase = RoomConnectionPhase.connected;
      call.roster(rejoined: true);
      await t.pumpAndSettle();
      expect(find.byTooltip('手机端'), findsNothing);
      expect(first, findsNothing);
      await t.tap(find.byTooltip('频道列表'));
      await t.pumpAndSettle();
      final channel = find.byKey(const ValueKey('space_channel_chat'));
      expect(t.getSize(channel).height, greaterThanOrEqualTo(48));
      await t.tap(channel);
      await t.pumpAndSettle();
      for (final key in ['chat_send_button', 'chat_attach_button']) {
        final action = find.byKey(Key(key));
        expect(t.getSize(action).width, greaterThanOrEqualTo(48));
        expect(t.getSize(action).height, greaterThanOrEqualTo(48));
      }
      await t.tap(find.byTooltip('成员与权限'));
      await t.pumpAndSettle();
      expect(
        t.getSize(find.byTooltip('管理 同一个昵称').first).height,
        greaterThanOrEqualTo(48),
      );
      await t.tap(find.byKey(const Key('space_roster_return')));
      await t.pumpAndSettle();
      expect(second.hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('chat_input_field')), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'six and ten callers fit the phone grid without horizontal scrolling',
    (t) async {
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      for (final (size, count) in [
        (const Size(320, 568), 6),
        (const Size(320, 568), 10),
        (const Size(360, 760), 10),
        (const Size(760, 360), 10),
      ]) {
        t.view.physicalSize = size;
        final call = _Call()..roster();
        call.members = [
          for (var i = 0; i < count; i++)
            RoomMemberView(
              participantId: 'extra-$i',
              nickname: '很长的用户名称不会挤掉设备类型 $i',
              role: 'member',
              isLocal: false,
              isSpeaking: i == 1,
              isMuted: i == 2,
              isHostMuted: false,
              isDeafened: false,
              inputMode: VoiceInputMode.vad,
              volume: 1,
              deviceKind: i.isEven ? 'mobile' : 'desktop',
              rttMs: 215,
            ),
        ];
        await t.pumpWidget(
          MaterialApp(
            home: SpacePanelView(
              client: _Chat(),
              call: call,
              current: 'default',
              dock: (_) => SizedBox(height: size.height < 400 ? 52 : 116),
            ),
          ),
        );
        await t.pumpAndSettle();
        final viewport = t.getRect(find.byKey(const Key('voice_members')));
        for (var i = 0; i < count; i++) {
          final card = find.byKey(ValueKey('voice_card_extra-$i'));
          expect(card.hitTestable(), findsOneWidget);
          final rect = t.getRect(card);
          expect(rect.height, greaterThanOrEqualTo(48));
          expect(viewport.contains(rect.bottomRight), isTrue);
        }
        if (size.width > size.height) {
          await t.tap(find.byTooltip('成员与权限'));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('space_roster_return')));
          await t.pumpAndSettle();
          expect(
            find.byKey(const Key('voice_members')).hitTestable(),
            findsOneWidget,
          );
        }
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'voice roster sorts by presence and matches ping and controls by live participant ID',
    (t) async {
      t.view.physicalSize = const Size(1200, 760);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final call = _Call()..roster();
      await t.pumpWidget(
        MaterialApp(
          home: SpacePanelView(client: _Chat(), call: call, current: 'default'),
        ),
      );
      await t.pumpAndSettle();
      Finder row(String who) => find.byKey(ValueKey('space-person-$who'));
      double? ping(String who) =>
          t.widget<VoicePing>(find.byKey(ValueKey('space-ping-$who'))).rttMs;
      expect(t.getTopLeft(row('a')).dy, lessThan(t.getTopLeft(row('me')).dy));
      expect(ping('a'), .8);
      expect(ping('b'), 42.6);
      expect(ping('other'), isNull);
      expect(
        find.descendant(
          of: row('b'),
          matching: find.byIcon(Icons.mic_off_rounded),
        ),
        findsOneWidget,
      );
      await t.longPress(
        find.descendant(of: row('b'), matching: find.byType(DreamAvatar)),
      );
      await t.pumpAndSettle();
      final slider=find.byKey(const ValueKey('room_volume_p-b'));
      expect(slider, findsOneWidget);
      expect(find.text('禁止开麦'), findsOneWidget);
      expect(find.text('移出语音'),findsOneWidget);
      await t.drag(slider,const Offset(75,0));
      await t.pumpAndSettle();
      expect(call.gains.keys,['p-b']);
      expect(call.gains['p-b'],greaterThan(1));
      await t.tapAt(const Offset(12,12));
      await t.pumpAndSettle();
      await t.tapAt(
        t.getCenter(row('a')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('room_volume_p-a')), findsOneWidget);
      await t.tapAt(const Offset(12, 12));
      await t.pumpAndSettle();
      call.roster(rejoined: true);
      await t.pumpAndSettle();
      expect(ping('a'), isNull);
      expect(ping('b'), 42.6);
    },
  );
}
