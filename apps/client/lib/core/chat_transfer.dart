part of 'api_client.dart';

const _partSize = 512 * 1024;
const _partTimeout = Duration(seconds: 60);

// Each draft upload has a stable key, including the first POST and the
// final acknowledgement. Retrying a lost response cannot post twice.
extension ChatTransfer on TuoMengApiClient {
  Future<Map<String, dynamic>> sendParts(
    String server,
    String path,
    String token,
    Stream<List<int>> input,
    int length, {
    String? name,
    bool Function()? active,
    void Function(int)? progress,
  }) async {
    final clock = Stopwatch()..start();
    final operation = name == null ? 'text' : 'upload';
    Diagnostics.event('chat.transfer', {
      'operation': operation,
      'phase': 'start',
      'bytes': length,
    });
    try {
      final result = await _sendParts(
        server,
        path,
        token,
        input,
        length,
        name: name,
        active: active,
        progress: progress,
      );
      Diagnostics.event('chat.transfer', {
        'operation': operation,
        'phase': 'success',
        'bytes': length,
        'durationMs': clock.elapsedMilliseconds,
      });
      return result;
    } catch (e) {
      Diagnostics.event('chat.transfer', {
        'operation': operation,
        'phase': 'failed',
        'code': Diagnostics.code(e),
        'durationMs': clock.elapsedMilliseconds,
      }, level: 'warn');
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _sendParts(
    String server,
    String path,
    String token,
    Stream<List<int>> input,
    int length, {
    String? name,
    bool Function()? active,
    void Function(int)? progress,
  }) async {
    if (length <= 0) throw const FormatException('不能发送空文件。');
    final uri = _buildUri(server, '/api/v1/$path/transfers');
    String? upload;
    final key = const Uuid().v4().replaceAll('-', '');
    var sent = 0;
    void check() {
      if (active?.call() == false) throw const FormatException('发送已取消。');
    }

    try {
    await for (final part in _parts(input, length, text: name == null)) {
      var attempts = 0;
      while (true) {
        check();
        final req = http.Request('POST', uri)
          ..followRedirects = false
          ..headers.addAll({
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/octet-stream',
            'X-Transfer-Key': key,
            'X-Upload-Size': '$length',
            'X-Upload-Offset': '$sent',
            'X-Upload-Id': ?upload,
            if (name == null)
              'X-Chat-Text': '1'
            else if (upload == null)
              'X-File-Name': Uri.encodeComponent(name),
          })
          ..bodyBytes = part;
        late http.StreamedResponse response;
        late Map<String,dynamic> reply;
        try {
          response = await _http.send(req).timeout(_partTimeout);
          reply = await _chatReply(response);
        } catch (e) {
          if ((e is! TimeoutException && e is! http.ClientException && e is! SocketException) ||
              ++attempts > 4) {
            rethrow;
          }
          await Future<void>.delayed(Duration(milliseconds: 160 << attempts));
          continue;
        }
        if (const {429,502,503,504}.contains(response.statusCode) && ++attempts <= 4) {
          final wait = int.tryParse(response.headers['retry-after'] ?? '');
          await Future<void>.delayed(wait != null ? Duration(seconds: wait.clamp(1, 60)) :
              Duration(milliseconds: 160 << attempts));
          continue;
        }
        if (response.statusCode != 201 && response.statusCode != 202) {
          throw TuoMengApiClient.parseErrorResponse(response.statusCode, reply);
        }
        sent += part.length;
        progress?.call(sent);
        if (sent == length && response.statusCode == 201) return reply;
        if (response.statusCode != 202 ||
            reply['received'] != sent ||
            reply['uploadId'] is! String ||
            (upload != null && reply['uploadId'] != upload)) {
          throw const FormatException('上传进度不一致，请重试。');
        }
        upload = reply['uploadId'] as String;
        break;
      }
    }
    throw const FormatException('文件已变化，请重新选择。');
    } finally {
      if (upload != null && sent < length && active?.call() == false) {
        try {
          final req = http.Request('DELETE',uri.replace(pathSegments: [...uri.pathSegments,upload]))
            ..followRedirects=false
            ..headers['Authorization']='Bearer $token';
          final res = await _http.send(req).timeout(const Duration(seconds:5));
          await res.stream.drain<void>().timeout(const Duration(seconds:3));
        } catch (e) {
          // The server also expires unfinished, unreachable uploads.
          Diagnostics.event('chat.transfer',{'phase':'cancelled','code': Diagnostics.code(e)},level:'warn');
        }
      }
    }
  }

  Stream<List<int>> chatBytes(
    String server,
    String path,
    String token,
    int expected,
  ) async* {
    final clock = Stopwatch()..start();
    try {
      yield* _chatContent(server, path, token, expected);
      Diagnostics.event('chat.transfer', {
        'operation': 'download',
        'phase': 'success',
        'bytes': expected,
        'durationMs': clock.elapsedMilliseconds,
      });
    } catch (e) {
      Diagnostics.event('chat.transfer', {
        'operation': 'download',
        'phase': 'failed',
        'code': Diagnostics.code(e),
        'durationMs': clock.elapsedMilliseconds,
      }, level: 'warn');
      rethrow;
    }
  }

  Stream<List<int>> _chatContent(
    String server,
    String path,
    String token,
    int expected,
  ) async* {
    final req = http.Request('GET', _buildUri(server, '/api/v1/$path'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token';
    final response = await _http.send(req).timeout(_partTimeout);
    if (response.statusCode != 200) {
      throw TuoMengApiClient.parseErrorResponse(
        response.statusCode,
        await _chatReply(response),
      );
    }
    var size = 0;
    await for (final block in response.stream.timeout(_partTimeout)) {
      size += block.length;
      if (size > expected) throw const FormatException('文件长度不符');
      yield block;
    }
    if (size != expected) throw const FormatException('文件不完整');
  }
}

Future<Map<String, dynamic>> _chatReply(http.StreamedResponse response) async {
  final data = BytesBuilder(copy: false);
  await for (final block in response.stream.timeout(_partTimeout)) {
    if (data.length + block.length > 65536) {
      throw const FormatException('上传回执异常');
    }
    data.add(block);
  }
  try {
    final json = jsonDecode(utf8.decode(data.takeBytes()));
    if (json is Map<String, dynamic>) return json;
  } on FormatException {
    // A proxy may return an empty response or a non-JSON error.
  }
  return {};
}

// Hold the final part until EOF. A changed/truncated source must never commit.
Stream<Uint8List> _parts(
  Stream<List<int>> input,
  int length, {
  required bool text,
}) async* {
  var buf = Uint8List(length.clamp(1, _partSize));
  var used = 0;
  var read = 0;
  await for (final data in input) {
    read += data.length;
    if (read > length) throw const FormatException('文件已变化，请重新选择。');
    var pos = 0;
    while (pos < data.length) {
      if (used == buf.length) {
        var cut = used;
        if (text && data[pos] & 0xc0 == 0x80) {
          do {
            cut--;
          } while (cut > 0 && buf[cut] & 0xc0 == 0x80);
        }
        yield Uint8List.sublistView(buf, 0, cut);
        final next = Uint8List(_partSize)..setRange(0, used - cut, buf, cut);
        buf = next;
        used -= cut;
      }
      final count = (data.length - pos).clamp(0, buf.length - used);
      buf.setRange(used, used + count, data, pos);
      pos += count;
      used += count;
    }
  }
  if (read != length) throw const FormatException('文件不完整，请重新选择。');
  if (used > 0) yield Uint8List.sublistView(buf, 0, used);
}
