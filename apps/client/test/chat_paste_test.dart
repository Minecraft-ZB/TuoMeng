import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/channel_chat.dart';
import 'package:tuomeng/features/room/chat_paste.dart';

class _Room extends Fake implements SpaceClient {
  @override
  String get id => 'team';
  final sent = <String>[];
  String? fail;
  bool muted = false;
  @override
  Future<HistoryPage> history(
    String channel, {
    int? after,
    int? before,
  }) async => HistoryPage({'messages': [], 'textMuted': muted});
  SpaceMessage _record(String channel, String text) {
    sent.add('$channel:$text');
    return SpaceMessage({
      'id': sent.length,
      'userId': 'me',
      'nickname': 'me',
      'text': 'ok',
      'createdAt': '2026-01-01T00:00:00Z',
    });
  }

  @override
  Future<SpaceMessage> post(String channel, String text) async =>
      _record(channel, text);
  @override
  Future<SpaceMessage> upload(
    String channel,
    String name,
    Uint8List bytes,
  ) async {
    if (fail == name) throw const FormatException('上传中断');
    return _record(channel, name);
  }
}

void main() {
  const channel = MethodChannel('tuomeng/chat_clipboard');
  final input = find.byKey(const Key('chat_input_field'));
  final send = find.byKey(const Key('chat_send_button'));
  late _Room room;
  late int reads;
  Object? result;
  Map<String, Object> file(String name) => {
    'name': name,
    'bytes': Uint8List.fromList([2, 3, 4]),
  };
  Future<void> mount(WidgetTester t, {String id = 'chat'}) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChannelChat(client: room, channel: id, self: 'self', title: ''),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(input);
    await t.pump();
  }

  Future<void> paste(WidgetTester t) async {
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyV);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
  }

  setUp(() {
    room = _Room();
    reads = 0;
    result = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if(call.method=='setDropTarget'){expect(call.arguments,isA<int>());return null;}
          expect(call.method, 'read');
          reads++;
          return result;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets(
    'Ctrl+V stages local files and text, retry sends only unacknowledged items',
    (t) async {
      await mount(t);
      await t.enterText(input, '一起看');
      expect(reads, 0);
      result = [file(r'folder\first.pdf'), file('two.txt')];
      await paste(t);
      expect(reads, 1);
      expect(room.sent, isEmpty);
      expect(find.text('first.pdf'), findsOneWidget);
      expect(find.text('two.txt'), findsOneWidget);
      room.fail = 'two.txt';
      await t.tap(send);
      await t.pumpAndSettle();
      expect(room.sent, ['chat:first.pdf']);
      expect(find.text('上传中断'), findsOneWidget);
      expect(find.text('一起看'), findsOneWidget);
      room.fail = null;
      await t.tap(send);
      await t.pumpAndSettle();
      expect(room.sent, ['chat:first.pdf', 'chat:two.txt', 'chat:一起看']);
      expect(find.text('two.txt'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'plain clipboard text replaces selection without treating paths as attachments',
    (t) async {
      await mount(t);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': '附件.txt'} : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.enterText(input, '前一后');
      final controller = t.widget<TextField>(input).controller!;
      controller.selection = const TextSelection(
        baseOffset: 1,
        extentOffset: 2,
      );
      await paste(t);
      expect(controller.text, '前附件.txt后');
      expect(room.sent, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'mobile attachment menu allows cancel, muted state clears drafts',
    (t) async {
      await mount(t);
      result = [file('notes.pdf')];
      await t.tap(find.byKey(const Key('chat_attach_button')));
      await t.pumpAndSettle();
      await t.tap(find.text('从剪贴板粘贴'));
      await t.pumpAndSettle();
      expect(find.text('notes.pdf'), findsOneWidget);
      await t.tap(find.byTooltip('移除附件'));
      await t.pumpAndSettle();
      expect(room.sent, isEmpty);
      expect(find.text('notes.pdf'), findsNothing);
      await paste(t);
      expect(find.text('notes.pdf'), findsOneWidget);
      room.muted = true;
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(find.text('notes.pdf'), findsNothing);
      expect(room.sent, isEmpty);
    },
  );

  testWidgets('composer preserves IME, Shift+Enter and channel drafts', (t) async {
    Future<void> open(String key) async {
      await t.pumpWidget(MaterialApp(home:Scaffold(body: ChannelChat(
          client:room,channel:key,draftScope:key,self:'self'))));
      await t.pumpAndSettle();
    }
    await open('first');
    final field = find.byKey(const Key('chat_input_field'));
    await t.enterText(field,'你好');
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pump();
    final input=t.widget<TextField>(field).controller!;
    expect(input.text,'你好\n');
    input.value=const TextEditingValue(text:'pinyin',composing:TextRange(start:0,end:6));
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(room.sent,isEmpty);
    t.testTextInput.updateEditingValue(const TextEditingValue(text:'nihao',
      selection:TextSelection.collapsed(offset:5),composing:TextRange(start:0,end:5)));
    await t.pump();
    await t.testTextInput.receiveAction(TextInputAction.send);
    await t.pump();
    expect(room.sent,isEmpty);
    expect(input.text,'nihao');
    input.text='未发的消息';
    await open('second');
    expect(t.widget<TextField>(field).controller!.text,isEmpty);
    await open('first');
    expect(t.widget<TextField>(field).controller!.text,'未发的消息');
    await t.tap(field);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(room.sent,['first:未发的消息']);
  });

  testWidgets('late paste must not upload into another channel', (t) async {
    await mount(t);
    final late = Completer<Object?>();
    result = late.future;
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyV);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pump();
    expect(reads, 1);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChannelChat(
            client: room,
            channel: 'other',
            self: 'self',
            title: '',
          ),
        ),
      ),
    );
    late.complete([file('private.txt')]);
    await t.pumpAndSettle();
    expect(find.text('private.txt'), findsNothing);
    await t.tap(send);
    await t.pumpAndSettle();
    expect(room.sent, isEmpty);
  });

  testWidgets(
    'screenshot and input method images need explicit send, with no implicit URL fetch',
    (t) async {
      await mount(t);
      final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      result = [
        {'name': '截图.png', 'bytes': image},
      ];
      await paste(t);
      expect(find.text('截图.png'), findsOneWidget);
      final field = t.widget<TextField>(input);
      field.contentInsertionConfiguration!.onContentInserted(
        KeyboardInsertedContent(
          mimeType: 'image/png',
          uri: 'content://test/phone',
          data: image,
        ),
      );
      await t.pumpAndSettle();
      expect(room.sent, isEmpty);
      expect(find.textContaining('待发送'), findsNWidgets(2));
      await t.tap(send);
      await t.pumpAndSettle();
      expect(room.sent.first, 'chat:截图.png');
      expect(room.sent.last, startsWith('chat:图片-'));
      expect(room.sent.last, endsWith('.png'));
    },
  );

  testWidgets(
    'long press on an empty Android field offers paste for a file without text',
    (t) async {
      await mount(t);
      result = [file('清单.pdf')];
      await t.longPress(input);
      await t.pumpAndSettle();
      expect(reads, 0);
      expect(find.text('粘贴'), findsOneWidget);
      await t.tap(find.text('粘贴'));
      await t.pumpAndSettle();
      expect(find.text('清单.pdf'), findsOneWidget);
      expect(room.sent, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('input method URI stays distinct from the clipboard', (t) async {
    await mount(t);
    const uri = 'content://provider/test';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.arguments, {'uri': uri});
          return [file('照片.jpg')];
        });
    t
        .widget<TextField>(input)
        .contentInsertionConfiguration!
        .onContentInserted(
          const KeyboardInsertedContent(mimeType: 'image/jpeg', uri: uri),
        );
    await t.pumpAndSettle();
    expect(find.text('照片.jpg'), findsOneWidget);
    expect(room.sent, isEmpty);
  });

  test('empty files still fail but count and combined byte size do not', () {
    expect(
      () => ChatAttachment.validate([], [ChatAttachment('file', Uint8List(0))]),
      throwsFormatException,
    );
    final large = ChatAttachment('b.pdf', Uint8List(10 * 1024 * 1024 + 1));
    expect(
      ChatAttachment.validate([large], List.filled(7, large)),
      hasLength(7),
    );
  });

  testWidgets(
    'long typing and paste preserve surrounding whitespace as one post',
    (t) async {
      await mount(t);
      final first = '  头部😀' * 680;
      final last = '换行\\文本\n' * 1200;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': last} : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.enterText(input, first);
      await paste(t);
      expect(t.widget<TextField>(input).controller!.text, '$first$last');
      await t.tap(send);
      await t.pumpAndSettle();
      expect(room.sent, ['chat:$first$last']);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'batch paste stays scrollable and sends every file in order',
    (t) async {
      await mount(t);
      result = [for (var i = 0; i < 17; i++) file('清单$i.pdf')];
      await paste(t);
      await t.tap(send);
      await t.pumpAndSettle();
      expect(room.sent, [for (var i = 0; i < 17; i++) 'chat:清单$i.pdf']);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
