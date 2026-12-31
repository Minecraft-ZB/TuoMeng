import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/space_client.dart';

void main() {
  const part = 512 * 1024;
  SpaceClient client(Future<http.Response> Function(http.Request) handle) =>
      SpaceClient(
        TuoMengApiClient(httpClient: MockClient(handle)),
        'https://example.org',
        'sample',
        'team',
        'Test',
      );

  for (final isText in [true, false]) {
    test(
      'round trip ${isText ? 'one long message' : 'an attachment larger than 20 MiB'}',
      () async {
        final text = '${'x' * (part - 1)}🌕${'\t中文\n' * 100000} end ';
        final bytes = isText
            ? utf8.encode(text)
            : Uint8List(20 * 1024 * 1024 + 9);
        bytes[bytes.length - 1] = isText ? 32 : 57;
        var received = 0;
        var count = 0;
        final service = client((r) async {
          expect(r.headers['authorization'], 'Bearer sample');
          if (r.method == 'GET') return http.Response.bytes(bytes, 200);
          expect(r.url.path.endsWith('/channels/chat/transfers'), isTrue);
          expect(r.followRedirects, isFalse);
          expect(r.headers['x-upload-size'], '${bytes.length}');
          expect(r.headers['x-upload-offset'], '$received');
          if (count++ > 0) expect(r.headers['x-upload-id'], 'id');
          if (isText) {
            expect(r.headers['x-chat-text'], '1');
            expect(utf8.decode(r.bodyBytes), isNotEmpty);
          } else if (count == 1) {
            expect(Uri.decodeComponent(r.headers['x-file-name']!), '文件.zip');
          }
          expect(r.bodyBytes.length, lessThanOrEqualTo(part));
          final end = received + r.bodyBytes.length;
          for (var i = received; i < end; i++) {
            if (r.bodyBytes[i - received] != bytes[i]) fail('byte mismatch $i');
          }
          received = end;
          if (received < bytes.length) {
            return http.Response(
              jsonEncode({'received': received, 'uploadId': 'id'}),
              202,
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'id': 1,
                'userId': 'a',
                'nickname': 'b',
                'createdAt': '2026-01-01T00:00:00Z',
                'text': isText ? 'x' : '',
                'attachment': {
                  'id': 'f',
                  'sizeBytes': received,
                  'name': 'a',
                  'mimeType': isText
                      ? 'text/plain; charset=utf-8'
                      : 'application/octet-stream',
                },
              }),
            ),
            201,
          );
        });
        final message = isText
            ? await service.post('chat', text)
            : await service.uploadStream(
                'chat',
                '文件.zip',
                Stream.fromIterable([
                  bytes.sublist(0, 108),
                  bytes.sublist(108),
                ]),
                bytes.length,
              );
        expect(received, bytes.length);
        expect(count, greaterThan(1));
        expect(message.file!.longMessage, isText);
        final result = await service.download('chat', message.file!);
        expect(result.length, bytes.length);
        if (isText) expect(utf8.decode(result), text);
        expect(result.last, bytes.last);
      },
    );
  }

  test(
    'a partial source or permission loss never sends the next block',
    () async {
      var calls = 0;
      final service = client((_) async {
        calls++;
        return http.Response('{}', 403);
      });
      await expectLater(
        service.uploadStream('chat', 'a', Stream.value([1]), 2),
        throwsFormatException,
      );
      expect(calls, 0);
      await expectLater(
        service.upload('chat', 'f', Uint8List(part * 3)),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 1);
    },
  );
}
