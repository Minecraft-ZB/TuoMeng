import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/channel_chat.dart';

final _lines = List.generate(80, (i) => '第${i + 1}行 🌙 原文 $i');
final _body = _lines.join('\n');

class _Chat extends Fake implements SpaceClient {
  bool append = false;
  @override
  Future<HistoryPage> history(String channel, {int? before, int? after}) async {
    return HistoryPage({
      'hasMore': false,
      'messages': [
        if (after == null || (append && after == 1))
          {
            'id': after == null ? 1 : 2,
            'userId': 'u',
            'nickname': '小满',
            'text': after == null ? _body : '刚到的消息',
            'createdAt': '2026-12-30T08:00:00Z',
          },
      ],
    });
  }
}

void main() {
  late _Chat client;
  String? clipboard;
  Future<void> mount(WidgetTester tester) async {
    clipboard = null;
    client = _Chat();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'] as String?;
        }
        return null;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChannelChat(client: client, channel: 'c', title: ''),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final body = find.byWidgetPredicate(
    (w) =>
        (w is Text && w.data == _body) ||
        (w is SelectableText && w.data == _body),
  );
  Offset lineStart(WidgetTester tester, int line) {
    final rect = tester.getRect(body);
    return rect.topLeft + Offset(1, (line + .5) * rect.height / _lines.length);
  }

  Future<void> wheel(WidgetTester tester, Offset at, int lines) async {
    await tester.sendEventToBinding(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: at,
        scrollDelta: Offset(
          0,
          lines * tester.getSize(body).height / _lines.length,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> copy(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  testWidgets(
    'reverse drag across screens keeps the original line after rolling both ways',
    (tester) async {
      await mount(tester);
      final mouse = await tester.startGesture(
        lineStart(tester, 75),
        kind: PointerDeviceKind.mouse,
      );
      final at = lineStart(tester, 68);
      await mouse.moveTo(at);
      await tester.pump();
      await wheel(tester, at, -35);
      await mouse.moveTo(lineStart(tester, 31));
      await tester.pump();
      await wheel(tester, lineStart(tester, 31), 5);
      await mouse.moveTo(lineStart(tester, 37));
      await mouse.up();
      await tester.pump();
      await copy(tester);
      expect(clipboard, '${_lines.sublist(37, 75).join('\n')}\n');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'wheel extends selection under a stationary mouse even while chat polls',
    (tester) async {
      await mount(tester);
      await wheel(tester, lineStart(tester, 69), -42);
      final mouse = await tester.startGesture(
        lineStart(tester, 22),
        kind: PointerDeviceKind.mouse,
      );
      final at = lineStart(tester, 27);
      await mouse.moveTo(at);
      await tester.pump();
      client.append = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      await wheel(tester, at, 33);
      await mouse.up();
      await tester.pump();
      await copy(tester);
      expect(clipboard, '${_lines.sublist(22, 60).join('\n')}\n');
      await wheel(tester, at, 30);
      expect(find.text('刚到的消息'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'wheel after mouse down without an initial drag selects the scrolled lines',
    (tester) async {
      await mount(tester);
      final at = lineStart(tester, 67);
      final mouse = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await wheel(tester, at, -25);
      await mouse.up();
      await tester.pump();
      await copy(tester);
      expect(clipboard, '${_lines.sublist(42, 67).join('\n')}\n');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'mouse can copy the whole post from the first through the final character',
    (tester) async {
      await mount(tester);
      await wheel(tester, lineStart(tester, 69), -100);
      final mouse = await tester.startGesture(
        lineStart(tester, 0),
        kind: PointerDeviceKind.mouse,
      );
      final at = lineStart(tester, 6);
      await mouse.moveTo(at);
      await tester.pump();
      await wheel(tester, at, 100);
      await mouse.moveTo(lineStart(tester, 79) + const Offset(380, 0));
      await mouse.up();
      await tester.pump();
      await copy(tester);
      expect(clipboard, _body);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'right click copies the entire post including text off screen',
    (tester) async {
      await mount(tester);
      await tester.tapAt(
        lineStart(tester, 77) + const Offset(14, 0),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制全文'));
      await tester.pumpAndSettle();
      expect(clipboard, _body);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
