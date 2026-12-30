import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../core/api_client.dart';

/// Clipboard access is user-initiated only. Nothing is polled or persisted.
/// Never turn plain text paths, links or URI strings into file reads.
class ChatAttachment {
  const ChatAttachment(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
  static const maxFiles = 5;
  static const maxTotal = 20 * 1024 * 1024;
  static const _channel = MethodChannel('tuomeng/chat_clipboard');

  static List<ChatAttachment> validate(
    List<ChatAttachment> current,
    List<ChatAttachment> additions,
  ) {
    if (current.length + additions.length > maxFiles) {
      throw const FormatException('一次最多发送 5 个附件。');
    }
    final sanitized = <ChatAttachment>[];
    var total = current.fold<int>(0, (n, f) => n + f.bytes.length);
    for (final item in additions) {
      if (item.bytes.isEmpty ||
          item.bytes.length > TuoMengApiClient.attachmentLimit) {
        throw const FormatException('附件不能为空，每个文件最大 10 MB。');
      }
      total += item.bytes.length;
      if (total > maxTotal) throw const FormatException('待发送附件合计不能超过 20 MB。');
      var filename = p.windows
          .basename(item.name)
          .replaceAll(
            RegExp(r'[<>:"/\\|?*\x00-\x1f\u202a-\u202e\u2066-\u2069]'),
            '_',
          )
          .trim()
          .replaceFirst(RegExp(r'[. ]+$'), '');
      if (filename.isEmpty) filename = '附件';
      if (RegExp(
        r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
        caseSensitive: false,
      ).hasMatch(filename)) {
        filename = '_$filename';
      }
      if (utf8.encode(filename).length > 240) {
        throw const FormatException('文件名太长，请缩短后再发送。');
      }
      sanitized.add(ChatAttachment(filename, item.bytes));
    }
    return sanitized;
  }

  static Future<List<ChatAttachment>> read({String? uri}) async {
    try {
      final items = await _channel.invokeListMethod<Object?>(
        'read',
        uri == null ? null : {'uri': uri},
      );
      if (uri != null && (items == null || items.isEmpty)) {
        throw const FormatException('未能读取输入法图片，请用加号选择图片。');
      }
      if (items == null || items.isEmpty) return const [];
      return [
        for (final item in items)
          switch (item) {
            {'name': final String name, 'bytes': final Uint8List bytes} =>
              ChatAttachment(name, bytes),
            _ => throw const FormatException('未能读取附件，请用左侧加号选择文件。'),
          },
      ];
    } on MissingPluginException {
      if (uri != null) throw const FormatException('请用加号选择图片。');
      return const [];
    } on PlatformException catch (e) {
      throw FormatException(switch (e.code) {
        'too_large' => '附件大小超过限制，每个最大 10 MB，合计最大 20 MB。',
        'too_many' => '一次最多粘贴 5 个文件。',
        'unsupported' => '暂不支持粘贴这种内容，请使用左侧加号选择文件。',
        _ => '暂时无法读取剪贴板，请重新复制或用左侧加号选择文件。',
      });
    }
  }

  static const imageTypes = <String, String>{
    'image/png': 'png',
    'image/jpeg': 'jpg',
    'image/gif': 'gif',
    'image/webp': 'webp',
    'image/bmp': 'bmp',
    'image/avif': 'avif',
    'image/heic': 'heic',
  };

  static ChatAttachment inserted(KeyboardInsertedContent content) {
    final ext = imageTypes[content.mimeType];
    final data = content.data;
    if (ext == null || data == null || data.isEmpty) {
      throw const FormatException('输入法没有提供图像，请用左侧加号选择图片。');
    }
    return ChatAttachment(
      '图片-${DateTime.now().millisecondsSinceEpoch}.$ext',
      data,
    );
  }
}
