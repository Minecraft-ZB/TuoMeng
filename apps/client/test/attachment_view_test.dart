import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/attachment_view.dart';

class _Client extends Fake implements SpaceClient {
  _Client(this.content);
  final Uint8List content;
  int downloads = 0;
  bool blocked = false;
  @override
  Stream<List<int>> downloadStream(String channel, SharedFile file) async* {
    yield await download(channel, file);
  }

  @override
  Future<Uint8List> download(String channel, SharedFile file) async {
    expect(channel, 'default');
    expect(file.id, 'file-1');
    downloads++;
    if (blocked) {
      throw const ApiException(
        code: ApiErrorCode.unauthorized,
        statusCode: 403,
        message: 'denied',
      );
    }
    return content;
  }
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const chooser = MethodChannel('plugins.flutter.io/file_selector');
  late _Client client;
  late List<String> suggestions;
  String? output;

  setUp(() {
    output = null;
    suggestions = [];
    messenger.setMockMethodCallHandler(chooser, (call) async {
      expect(call.method, 'getSavePath');
      suggestions.add(call.arguments['suggestedName'] as String);
      return output;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(chooser, null));

  Future<void> mount(
    WidgetTester tester,
    String name,
    String mime,
    Uint8List bytes,
  ) async {
    client = _Client(bytes);
    final file = SharedFile({
      'id': 'file-1',
      'name': name,
      'mimeType': mime,
      'sizeBytes': bytes.length,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 210,
            child: SharedFileTile(
              client: client,
              channel: 'default',
              file: file,
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(client.downloads, file.image ? 1 : 0);
  }

  // File writes and ui.Codec run off the widget test's fake clock. Let
  // each platform step complete, then deliver its result on the next frame.
  Future<void> settleNative(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 100; i++) {
      if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          find.byType(LinearProgressIndicator).evaluate().isEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();
  }

  Future<void> preview(WidgetTester tester) async {
    await tester.tap(find.text('预览'));
    await settleNative(tester);
  }

  testWidgets(
    'plain text is selectable and saving after a block requires a fresh download',
    (tester) async {
      const message = '<a href="https://example.org">原文</a>';
      await mount(
        tester,
        '说明.md',
        'application/octet-stream',
        utf8.encode(message),
      );
      await preview(tester);
      expect(
        tester.widget<SelectableText>(find.byType(SelectableText)).data,
        message,
      );
      expect(client.downloads, 1);
      client.blocked = true;
      output = 'unreachable.txt';
      await tester.tap(find.text('另存原件'));
      await settleNative(tester);
      expect(suggestions, ['说明.md']);
      expect(client.downloads, 2);
      expect(find.text('当前无法访问此附件。'), findsOneWidget);
      expect(find.text('文件已保存'), findsNothing);
      await preview(tester);
      expect(find.byType(SelectableText), findsNothing);
      expect(client.downloads, 3);
    },
  );

  testWidgets(
    'generic file shows metadata and the system dialog can cancel before any download',
    (tester) async {
      await mount(
        tester,
        r'..\docs\CON.zip',
        'application/zip',
        Uint8List(1024),
      );
      expect(find.text('ZIP 文件 · 1 KB'), findsOneWidget);
      expect(find.text('预览'), findsNothing);
      await tester.tap(find.text('另存为'));
      await tester.pumpAndSettle();
      expect(suggestions, ['_CON.zip']);
      expect(client.downloads, 0);
      expect(find.text('文件已保存'), findsNothing);
    },
  );

  testWidgets('saving writes original bytes to the chosen file only', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('attachment-test-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File.fromUri(temp.uri.resolve('file.pdf'));
    output = file.path;
    final data = Uint8List.fromList([0, 0xff, 5, 8]);
    await mount(tester, '演示.pdf', 'application/pdf', data);
    await tester.tap(find.text('另存为'));
    await settleNative(tester);
    expect(file.readAsBytesSync(), data);
    expect(find.text('文件已保存'), findsOneWidget);
    expect(client.downloads, 1);
  });

  testWidgets(
    'long text keeps the end, binary data cannot be rendered as text',
    (tester) async {
      final prefix = 'x' * 31999;
      await mount(tester, '长文.txt', 'text/plain', utf8.encode('$prefix🌙结尾'));
      await preview(tester);
      expect(
        tester.widget<SelectableText>(find.byType(SelectableText)).data,
        '$prefix🌙结尾',
      );
      expect(find.text('复制全文'), findsOneWidget);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      await mount(
        tester,
        'binary.txt',
        'text/plain',
        Uint8List.fromList([1, 0, 2]),
      );
      await preview(tester);
      expect(find.byType(SelectableText), findsNothing);
      expect(find.text('无法按 UTF-8 文本预览此文件。'), findsOneWidget);
    },
  );

  testWidgets('long document pages preserve emoji across byte boundaries', (
    tester,
  ) async {
    final value = '${'x' * 32767}🌙${'汉字' * 18000}尾巴';
    await mount(
      tester,
      '长消息.txt',
      'text/plain; charset=utf-8',
      utf8.encode(value),
    );
    await tester.tap(find.text('展开全文'));
    await settleNative(tester);
    final joined = StringBuffer();
    for (var page = 0; page < 5; page++) {
      if (page > 0) {
        await tester.tap(find.byTooltip('下一页'));
        await settleNative(tester);
      }
      joined.write(
        tester.widget<SelectableText>(find.byType(SelectableText)).data,
      );
    }
    expect(joined.toString(), value);
    expect(find.text('复制全文'), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
  });

  Uint8List gif() =>
      base64Decode('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==');

  testWidgets('images load automatically and enlarge only on request', (
    tester,
  ) async {
    // Even a 4097 x 1 canvas scales to a non-zero height.
    await mount(tester, '图.gif', 'image/gif', gif()..[7] = 0x10);
    await settleNative(tester);
    expect(find.byType(InteractiveViewer), findsNothing);
    final thumb = tester
        .widget<RawImage>(find.byKey(const ValueKey('inline-file-1')))
        .image!;
    expect((thumb.width, thumb.height), (768, 1));
    expect(client.downloads, 1);
    await preview(tester);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    final image = tester
        .widget<RawImage>(
          find.descendant(
            of: find.byType(InteractiveViewer),
            matching: find.byType(RawImage),
          ),
        )
        .image!;
    expect((image.width, image.height), (2048, 1));
    expect(client.downloads, 2);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsNothing);
  });

  testWidgets(
    'blocked inline viewer removes the image on the next permission check',
    (tester) async {
      await mount(tester, '图.gif', 'image/gif', gif());
      await settleNative(tester);
      expect(find.byKey(const ValueKey('inline-file-1')), findsOneWidget);
      client.blocked = true;
      await preview(tester);
      expect(find.byKey(const ValueKey('inline-file-1')), findsNothing);
      expect(find.text('当前无法访问此附件。'), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsNothing);
    },
  );

  testWidgets('a compressed GIF with an oversized canvas is not decoded', (
    tester,
  ) async {
    final data = gif()..[7] = 0x20;
    await mount(tester, '巨图.gif', 'image/gif', data);
    await preview(tester);
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.text('图片尺寸过大，无法在这里预览。'), findsOneWidget);
    expect(find.text('另存原件'), findsOneWidget);
  });
}
