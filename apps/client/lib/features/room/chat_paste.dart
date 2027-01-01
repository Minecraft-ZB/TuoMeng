import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'package:file_selector/file_selector.dart';

int _lastDropSession = 0;
int _currentDropSession = 0;

/// Listen only while the visible text composer is editable. Files become
/// local drafts. No content is read or sent until the user clicks Send.
Stream<List<ChatAttachment>> get chatFileDrops {
  if (defaultTargetPlatform != TargetPlatform.windows) return const Stream.empty();
  const channel = ChatAttachment._channel;
  late StreamController<List<ChatAttachment>> events;
  late int session;

  Future<void> setTarget(int id) async {
    try {
      await channel.invokeMethod<void>('setDropTarget', id);
    } on MissingPluginException {
      // An older platform shell can still use the file picker.
    } on PlatformException {
      if (id != 0 && _currentDropSession == id && events.hasListener) {
        events.addError(const FormatException('拖入文件暂时不可用，请点加号选择文件。'));
      }
    }
  }

  events = StreamController<List<ChatAttachment>>(
    sync: true,
    onListen: () {
      session = _currentDropSession = ++_lastDropSession;
      channel.setMethodCallHandler((call) async {
        if (call.method != 'drop' || call.arguments is! Map) return null;
        final data = call.arguments as Map;
        final files = data['files'];
        final active = _currentDropSession == session &&
            data['session'] == session && events.hasListener && !events.isPaused;
        final items = <ChatAttachment>[];
        if (files is List) {
          for (final entry in files) {
            if (entry case {'name': final String name, 'native': final String id, 'size': final int size}) {
              items.add(ChatAttachment.source(name, size, native: id));
            }
          }
        }
        if (active && items.isNotEmpty && files is List && items.length == files.length) {
          events.add(items);
        } else {
          if (active) events.addError(const FormatException('无法拖入这些文件，请选择已下载到本机的普通文件。'));
          await Future.wait(items.map((item) => item.release()));
        }
        return null;
      });
      unawaited(setTarget(session));
    },
    onCancel: () async {
      if (_currentDropSession != session) return;
      _currentDropSession = 0;
      // Leave the handler in place to release stale drafts already in transit.
      await setTarget(0);
    },
  );
  return events.stream;
}

/// Clipboard access is user-initiated only. Native drafts live only until removal, sending or channel exit.
/// Never turn plain text paths, links or URI strings into file reads.
class ChatAttachment {
  ChatAttachment(this.name, Uint8List data)
    : bytes = data,
      length = data.length,
      picked = null,
      native = null;
  ChatAttachment.source(this.name, this.length, {this.picked, this.native})
    : bytes = null;
  final String name;
  final int length;
  final Uint8List? bytes;
  final XFile? picked;
  final String? native;

  Stream<List<int>> openRead() async* {
    if (picked != null) {
      yield* picked!.openRead();
    } else if (native != null) {
      var offset = 0;
      while (offset < length) {
        final chunk = await _channel.invokeMethod<Uint8List>('readPart', {
          'id': native,
          'offset': offset,
        });
        if (chunk == null || chunk.isEmpty || offset + chunk.length > length) {
          throw const FormatException('未能完整读取附件，请重新粘贴。');
        }
        yield chunk;
        offset += chunk.length;
      }
    } else {
      yield bytes!;
    }
  }

  Future<void> release() async {
    if (native == null) return;
    try {
      await _channel.invokeMethod<void>('release', native);
    } on PlatformException {
      // The native owner also releases remaining drafts on detach.
    }
  }

  static const _channel = MethodChannel('tuomeng/chat_clipboard');

  static List<ChatAttachment> validate(
    List<ChatAttachment> current,
    List<ChatAttachment> additions,
  ) {
    final sanitized = <ChatAttachment>[];
    for (final item in additions) {
      if (item.length <= 0) throw const FormatException('附件不能为空。');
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
        var ext = p.extension(filename);
        if (utf8.encode(ext).length > 40) ext = '';
        final head = StringBuffer();
        var size = utf8.encode(ext).length;
        for (final rune in filename.runes) {
          final char = String.fromCharCode(rune);
          size += utf8.encode(char).length;
          if (size > 240) break;
          head.write(char);
        }
        filename =
            '${head.toString().trimRight().replaceFirst(RegExp(r'[. ]+$'), '')}$ext';
        if (filename.isEmpty) filename = '附件';
      }
      sanitized.add(
        item.bytes != null
            ? ChatAttachment(filename, item.bytes!)
            : ChatAttachment.source(
                filename,
                item.length,
                picked: item.picked,
                native: item.native,
              ),
      );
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
            {
              'name': final String name,
              'native': final String id,
              'size': final int size,
            } =>
              ChatAttachment.source(name, size, native: id),
            _ => throw const FormatException('未能读取附件，请用左侧加号选择文件。'),
          },
      ];
    } on MissingPluginException {
      if (uri != null) throw const FormatException('请用加号选择图片。');
      return const [];
    } on PlatformException catch (e) {
      throw FormatException(switch (e.code) {
        'too_large' => '截图占用内存过大，请改用加号发送原文件。',
        'storage' => '设备存储空间不足，无法暂存剪贴板文件。',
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
