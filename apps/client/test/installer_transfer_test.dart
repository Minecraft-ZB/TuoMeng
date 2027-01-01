import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/installer_transfer.dart';

void main() {
  test('a Wi-Fi route change pauses a background transfer and preserves the resumable prefix', () async {
    final dir = await Directory.systemTemp.createTemp('tm-wifi-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.part');
    var wifi = true;
    Stream<List<int>> blocks() async* {
      yield [1, 2];
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      wifi = false;
      yield [3, 4];
    }
    final client = MockClient.streaming((request, body) async =>
        http.StreamedResponse(blocks(), 200, contentLength: 4));
    final completed = await fetchInstaller(
      client: client,
      uri: Uri.parse('https://download.example/update'),
      timeout: const Duration(seconds: 5),
      file: file,
      size: 4,
      cancelled: () => false,
      networkAllowed: () async => wifi,
      progress: (_) {},
    );
    expect(completed, isFalse);
    expect(await file.readAsBytes(), [1, 2]);
  });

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
