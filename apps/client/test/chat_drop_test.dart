import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/features/room/chat_paste.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuomeng/chat_clipboard');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  Future<void> drop(int id, [String? key]) async {
    final replied = Completer<void>();
    final message = channel.codec.encodeMethodCall(
      MethodCall('drop', {
        'session': id,
        if (key != null)
          'files': [
            {'name': '测试.png', 'size': 4294967298, 'native': key},
          ],
      }),
    );
    await messenger.handlePlatformMessage(
      channel.name,
      message,
      (_) => replied.complete(),
    );
    await replied.future;
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('拖入只生成草稿，切换频道、离开后在途的文件会释放', () async {
    final drafts = <ChatAttachment>[];
    final a = chatFileDrops.listen(drafts.addAll);
    final first = calls.single.arguments as int;
    expect(calls.single.method, 'setDropTarget');
    await drop(first, 'first');
    expect(drafts.single.name, '测试.png');
    expect(drafts.single.bytes, isNull);
    expect(drafts.single.length, 4294967298);
    expect(calls, hasLength(1));
    await drafts.removeLast().release();
    final b = chatFileDrops.listen(drafts.addAll);
    final second = calls.last.arguments as int;
    await a.cancel();
    expect(second, isNot(first));
    expect(calls.last.arguments, second);
    await drop(first, 'stale');
    expect(drafts, isEmpty);
    expect(calls.last.method, 'release');
    expect(calls.last.arguments, 'stale');
    await drop(second, 'second');
    expect(drafts.single.native, 'second');
    await drafts.removeLast().release();
    await b.cancel();
    expect(calls.last.arguments, 0);
    await drop(second, 'after-cancel');
    expect(drafts, isEmpty);
    expect(calls.last.method, 'release');
    expect(calls.last.arguments, 'after-cancel');
  });

  test('不支持的拖入内容显示错误，安卓不会启用 Windows 拖放', () async {
    final errors = <Object>[];
    final sub = chatFileDrops.listen(
      (_) => fail('unexpected'),
      onError: errors.add,
    );
    await drop(calls.single.arguments as int);
    expect(errors.single, isA<FormatException>());
    await sub.cancel();
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await chatFileDrops.isEmpty, isTrue);
    expect(calls, isEmpty);
  });
}
