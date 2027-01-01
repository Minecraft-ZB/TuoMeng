import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

/// A partial file is named for the SHA-256 in the signed manifest. Completion
/// here only means "all bytes received". Signature verification always follows.
Future<bool> fetchInstaller({
  required http.Client client,
  required Uri uri,
  required Duration timeout,
  required File file,
  required int? size,
  required bool Function() cancelled,
  Future<bool> Function()? networkAllowed,
  required void Function(double progress) progress,
}) async {
  var offset = await file.exists() ? await file.length() : 0;
  final length = size ?? 0;
  if (offset > 0 && (length <= 0 || offset > length)) {
    await file.delete();
    offset = 0;
  }
  if (cancelled()) return false;
  if (offset != 0 && offset == length) return true;
  if (networkAllowed != null && !await networkAllowed()) return false;
  if (cancelled()) return false;
  final request = http.Request('GET', uri)..followRedirects = false;
  request.headers['Accept-Encoding'] = 'identity';
  if (offset > 0) request.headers['Range'] = 'bytes=$offset-';
  final reply = await client.send(request).timeout(timeout);
  if (reply.statusCode == 200) {
    // Older servers ignore Range. Truncate instead of appending a second copy.
    offset = 0;
  } else if (reply.statusCode != 206 ||
      offset == 0 ||
      reply.headers['content-range'] != 'bytes $offset-${length - 1}/$length') {
    await reply.stream.listen(null).cancel();
    if (reply.statusCode == 416 || reply.statusCode == 206) {
      throw const FormatException('续传位置无效');
    }
    throw HttpException('下载暂不可用 (${reply.statusCode})');
  }
  final total = length > 0 ? length : reply.contentLength ?? 0;
  var received = offset;
  final routeAge = Stopwatch()..start();
  var lastPercent = 0;
  final output = await file.open(
    mode: offset == 0 ? FileMode.write : FileMode.append,
  );
  try {
    await for (final block in reply.stream.timeout(timeout)) {
      if (cancelled()) return false;
      // Check the Android route again during a long background download.
      // A paused transfer keeps the signed-manifest-specific .part file.
      if (networkAllowed != null && routeAge.elapsedMilliseconds >= 1000) {
        if (!await networkAllowed() || cancelled()) return false;
        routeAge.reset();
      }
      received += block.length;
      if (total > 0 && received > total) throw const FormatException('安装包大小不符');
      await output.writeFrom(block);
      if (total > 0 && received * 100 ~/ total > lastPercent) {
        lastPercent = received * 100 ~/ total;
        progress(received / total);
      }
    }
    if (cancelled()) return false;
    await output.flush();
  } finally {
    await output.close();
  }
  if (received == 0 || (total > 0 && received != total)) {
    throw const HttpException('安装包尚未下载完成');
  }
  return true;
}
