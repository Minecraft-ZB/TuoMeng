import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

import '../../core/models.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';

bool get _canSave => Platform.isWindows || Platform.isMacOS || Platform.isLinux;

// Neither the sender's path nor invisible direction overrides should reach
// the system's Save As dialog. Only the user-selected path is written.
String _fileName(String name) {
  final base = path.windows
      .basename(name)
      .replaceAll(
        RegExp(r'[<>:"/\\|?*\x00-\x1f\u202a-\u202e\u2066-\u2069]'),
        '_',
      )
      .trim()
      .replaceFirst(RegExp(r'[. ]+$'), '');
  if (base.isEmpty) return '附件';
  if (RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(base)) {
    return '_$base';
  }
  return base;
}

// Private channel images are never put into Flutter's global image cache.
// Even a tiny compressed file can describe a very large bitmap.
Future<({ui.Image image, bool animated})> _firstFrame(
  Uint8List data,
  int edge,
) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(data);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final w = descriptor.width, h = descriptor.height;
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || w * h > 16777216) {
      throw const FormatException('图片尺寸过大，无法在这里预览。');
    }
    final scale = math.min(1.0, edge / math.max(w, h));
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (w * scale).round()),
      targetHeight: math.max(1, (h * scale).round()),
    );
    final frame = await codec.getNextFrame();
    return (image: frame.image, animated: codec.frameCount > 1);
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

// Limit both authenticated transfers and simultaneous image decodes. Queued
// tiles are checked again after scrolling, a channel switch or revocation.
class _ImageQueue {
  static final _queue = Queue<Future<void> Function()>();
  static int _running = 0;
  static void add(Future<void> Function() work) {
    _queue.add(work);
    _next();
  }

  static void _next() {
    if (_running >= 2 || _queue.isEmpty) return;
    _running++;
    unawaited(
      _queue.removeFirst()().whenComplete(() {
        _running--;
        _next();
      }),
    );
  }
}

class SharedFileTile extends StatefulWidget {
  const SharedFileTile({
    super.key,
    required this.client,
    required this.channel,
    required this.file,
  });

  final SpaceClient client;
  final String channel;
  final SharedFile file;

  @override
  State<SharedFileTile> createState() => _SharedFileTileState();
}

class _SharedFileTileState extends State<SharedFileTile> {
  bool _busy = false, _saved = false;
  String? _error;
  ui.Image? _thumb;
  bool _unavailable = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  void _loadImage() {
    final revision = ++_request;
    _thumb?.dispose();
    _thumb = null;
    _unavailable = false;
    final source = widget;
    if (!source.file.image) return;
    _ImageQueue.add(() async {
      if (!mounted || revision != _request) return;
      try {
        final data = await source.client.download(source.channel, source.file);
        if (!mounted || revision != _request) return;
        final decoded = await _firstFrame(data, 768);
        if (!mounted || revision != _request) {
          decoded.image.dispose();
          return;
        }
        setState(() => _thumb = decoded.image);
      } catch (_) {
        if (mounted && revision == _request) {
          setState(() => _unavailable = true);
        }
      }
    });
  }

  @override
  void dispose() {
    _request++;
    _thumb?.dispose();
    super.dispose();
  }

  bool _sameFile(SharedFileTile other) =>
      mounted &&
      identical(other.client, widget.client) &&
      other.channel == widget.channel &&
      other.file.id == widget.file.id;

  @override
  void didUpdateWidget(SharedFileTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_sameFile(oldWidget)) {
      _loadImage();
      _busy = _saved = false;
      _error = null;
    }
  }

  Future<void> _open({required bool preview}) async {
    if (_busy) return;
    final source = widget;
    final name = _fileName(source.file.name);
    setState(() {
      _busy = true;
      _saved = false;
      _error = null;
    });
    try {
      if (preview) {
        final data = await source.client.download(source.channel, source.file);
        if (!mounted || !_sameFile(source)) return;
        final save = await showDialog<bool>(
          context: context,
          builder: (_) => _Preview(file: source.file, data: data),
        );
        if (save != true || !_sameFile(source)) return;
      }
      final target = await getSaveLocation(suggestedName: name);
      if (target == null || !_sameFile(source)) return;
      // A preview is not an authorization to download again. Membership
      // may have changed while the preview or system dialog was open.
      final bytes = await source.client.download(source.channel, source.file);
      if (!_sameFile(source)) return;
      await File(target.path).writeAsBytes(bytes, flush: true);
      if (_sameFile(source)) _saved = true;
    } catch (e) {
      if (_sameFile(source)) {
        if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
          _request++;
          _thumb?.dispose();
          _thumb = null;
          _unavailable = true;
        }
        _error = switch (e) {
          ApiException(statusCode: 401 || 403 || 404) => '当前无法访问此附件。',
          FileSystemException() => '无法写入，请换个位置保存。',
          FormatException() => '文件不完整，请重试。',
          _ => spaceError(e),
        };
      }
    } finally {
      if (_sameFile(source)) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final name = _fileName(file.name);
    final ext = path.extension(name).replaceFirst('.', '').toUpperCase();
    final kind = file.image
        ? '图片'
        : file.text
        ? '文本'
        : ext.isEmpty
        ? '文件'
        : '$ext 文件';
    final icon = file.image
        ? Icons.image_outlined
        : file.text
        ? Icons.description_outlined
        : Icons.insert_drive_file_outlined;
    final action = TextButton.styleFrom(
      foregroundColor: dreamMint,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      minimumSize: const Size(0, 34),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    );
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
      decoration: BoxDecoration(
        color: nightBase,
        border: Border.all(color: nightLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (file.image) ...[
            if (_unavailable)
              TextButton.icon(
                onPressed: () => setState(_loadImage),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('图片加载失败，点此重试'),
              )
            else if (_thumb == null)
              const SizedBox(
                height: 106,
                child: Center(
                  child: SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else
              Semantics(
                button: true,
                label: '放大图片 $name',
                child: InkWell(
                  onTap: _busy ? null : () => _open(preview: true),
                  borderRadius: BorderRadius.circular(8),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: 372,
                        maxHeight: 242,
                      ),
                      child: RawImage(
                        key: ValueKey('inline-${file.id}'),
                        image: _thumb,
                        fit: BoxFit.contain,
                        width: _thumb!.width.toDouble(),
                        height: _thumb!.height.toDouble(),
                      ),
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Icon(icon, color: dreamLilac, size: 24),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: name,
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          color: moonlight,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    Text(
                      '$kind · ${file.size}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: starlight, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 4,
            children: [
              if (file.image || file.text)
                TextButton.icon(
                  style: action,
                  onPressed: _busy ? null : () => _open(preview: true),
                  icon: const Icon(Icons.visibility_outlined, size: 16),
                  label: const Text('预览'),
                ),
              if (_canSave)
                TextButton.icon(
                  style: action,
                  onPressed: _busy ? null : () => _open(preview: false),
                  icon: const Icon(Icons.download_rounded, size: 16),
                  label: const Text('另存为'),
                )
              else if (!file.image && !file.text)
                const Text(
                  '请在电脑端另存',
                  style: TextStyle(color: starlight, fontSize: 12),
                ),
            ],
          ),
          if (_busy && ModalRoute.isCurrentOf(context) == true)
            const LinearProgressIndicator(
              minHeight: 2,
              color: dreamMint,
              backgroundColor: nightLine,
            ),
          if (_saved)
            const Text(
              '文件已保存',
              style: TextStyle(color: dreamMint, fontSize: 12),
            ),
          if (_error != null)
            Text(
              _error!,
              style: const TextStyle(color: dreamCoral, fontSize: 12),
            ),
        ],
      ),
    );
  }
}

class _Preview extends StatefulWidget {
  const _Preview({required this.file, required this.data});
  final SharedFile file;
  final Uint8List data;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  ui.Image? _image;
  String? _text, _error;
  bool _truncated = false, _animated = false;

  @override
  void initState() {
    super.initState();
    if (widget.file.image) {
      _decodeImage();
    } else {
      try {
        final value = utf8.decode(widget.data);
        if (value.contains('\x00')) throw const FormatException();
        // Bound the size of a single selectable paragraph, including logs
        // and minified JSON. Saving always uses the complete original.
        const limit = 32000;
        _truncated = value.length > limit;
        if (_truncated) {
          // Never split a UTF-16 surrogate pair at the preview boundary.
          final last = value.codeUnitAt(limit - 1);
          final end = last >= 0xd800 && last <= 0xdbff ? limit - 1 : limit;
          _text = value.substring(0, end);
        } else {
          _text = value;
        }
      } on FormatException {
        _error = '无法按 UTF-8 文本预览此文件。';
      }
    }
  }

  Future<void> _decodeImage() async {
    try {
      final decoded = await _firstFrame(widget.data, 2048);
      if (!mounted) {
        decoded.image.dispose();
        return;
      }
      setState(() {
        _animated = decoded.animated;
        _image = decoded.image;
      });
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取这张图片。');
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Widget _content() {
    if (_error != null) {
      return Center(
        child: Text(_error!, style: const TextStyle(color: dreamCoral)),
      );
    }
    if (_text != null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          _text!,
          style: const TextStyle(color: moonlight, height: 1.55),
        ),
      );
    }
    if (_image == null) {
      return const Center(child: CircularProgressIndicator(color: dreamMint));
    }
    return InteractiveViewer(
      maxScale: 8,
      child: RawImage(image: _image, fit: BoxFit.contain),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hint = _truncated
        ? '仅显示开头部分'
        : _image != null
        ? (_animated ? '仅预览首帧 · 滚轮或双指缩放' : '滚轮或双指缩放')
        : widget.file.size;
    return Dialog(
      backgroundColor: nightPanel,
      insetPadding: const EdgeInsets.all(18),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900, maxHeight: 680),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 16, right: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _fileName(widget.file.name),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: moonlight,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const CloseButton(color: starlight),
                ],
              ),
            ),
            Expanded(
              child: ColoredBox(color: nightBase, child: _content()),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      hint,
                      style: const TextStyle(color: starlight, fontSize: 12),
                    ),
                  ),
                  if (_canSave)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(context, true),
                      style: TextButton.styleFrom(foregroundColor: dreamMint),
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('另存原件'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
