import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/installer_transfer.dart';

void main() {
  for (final reply in [200, 206, 416]) {
    test('partial download handles status $reply', () async {
      final dir = await Directory.systemTemp.createTemp('tm-resume-');
      addTearDown(() => dir.delete(recursive: true));
      final file = await File('${dir.path}/test.part').writeAsString('abc');
      final client = MockClient((request) async {
        expect(request.headers['range'], 'bytes=3-');
        return http.Response(
          reply == 206 ? 'defgh' : 'abcdefgh',
          reply,
          headers: {if (reply == 206) 'content-range': 'bytes 3-7/8'},
        );
      });
      final result = fetchInstaller(
        client: client,
        uri: Uri.parse('https://download.example/update'),
        timeout: const Duration(seconds: 2),
        file: file,
        size: 8,
        cancelled: () => false,
        progress: (_) {},
      );
      if (reply == 416) {
        await expectLater(result, throwsFormatException);
      } else {
        expect(await result, isTrue);
        expect(await file.readAsString(), 'abcdefgh');
      }
    });
  }
}
