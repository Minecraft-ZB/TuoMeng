import 'dart:async';
import '../../core/diagnostics.dart';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, MethodChannel;
import 'package:path/path.dart' as path;

import '../../core/chat_cache.dart';
import '../../core/models.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'chat_paste.dart';

part 'chat_documents.dart';
part 'channel_images.dart';

const _fileAction = Color(0xffb6b9ff);
const _fileSurface = Color(0xff202128);

bool get _canSave =>
    Platform.isAndroid ||
    Platform.isWindows ||
    Platform.isMacOS ||
    Platform.isLinux;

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
    this.images,
    required this.file,
  });

  final SpaceClient client;
  final String channel;
  final ChannelImages? images;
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
    if (!source.file.image || !_inlineImage(source.file)) return;
    final images = source.images;
    if (images != null) {
      _thumb = images.lookup(source.file);
      if (_thumb != null) return;
      unawaited(
        images.fetch(source.file).then((_) {
          if (!mounted || revision != _request) return;
          setState(() {
            _thumb = images.lookup(source.file);
            _unavailable = _thumb == null;
          });
        }),
      );
      return;
    }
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
      identical(other.images, widget.images) &&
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
        bool? save;
        if (source.file.text &&
            (source.file.longMessage || source.file.bytes > 128 * 1024)) {
          save = await showDialog<bool>(
            context: context,
            builder: (_) =>
                _TextDocument(source: source, active: () => _sameFile(source)),
          );
        } else {
          final data = await source.client.download(
            source.channel,
            source.file,
          );
          if (!mounted || !_sameFile(source)) return;
          save = await showDialog<bool>(
            context: context,
            builder: (_) => _Preview(file: source.file, data: data),
          );
        }
        if (save != true || !_sameFile(source)) return;
      }
      // Membership is checked again, even after a successful preview.
      final saved = await _saveDocument(source, name, () => _sameFile(source));
      if (_sameFile(source)) _saved = saved;
    } catch (e) {
      if (_sameFile(source)) {
        if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
          _request++;
          source.images?.revoke(source.file);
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

  Widget _picture(String name) {
    if (_unavailable) {
      return TextButton.icon(
        onPressed: () => setState(_loadImage),
        icon: const Icon(Icons.refresh_rounded, size: 18),
        label: const Text('图片加载失败，点此重试'),
      );
    }
    final image = _thumb;
    if (image == null) {
      final previous = widget.images?.dimensions(widget.file);
      if (previous != null) {
        return LayoutBuilder(
          builder: (_, bounds) {
            final scale = math.min(
              1.0,
              math.min(bounds.maxWidth / previous.width, 280 / previous.height),
            );
            return SizedBox(
              width: math.max(1, previous.width * scale),
              height: math.max(1, previous.height * scale),
            );
          },
        );
      }
      return Container(
        height: 106,
        decoration: BoxDecoration(
          color: _fileSurface,
          borderRadius: BorderRadius.circular(8),
        ),
        alignment: Alignment.center,
        child: const SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2, color: _fileAction),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, bounds) {
        // Size the tap target to the image itself, including tall screenshots.
        final scale = math.min(
          1.0,
          math.min(bounds.maxWidth / image.width, 280 / image.height),
        );
        return Semantics(
          button: true,
          label: '放大图片 $name',
          child: InkWell(
            onTap: _busy ? null : () => _open(preview: true),
            borderRadius: BorderRadius.circular(8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: RawImage(
                key: ValueKey('inline-${widget.file.id}'),
                image: image,
                fit: BoxFit.contain,
                width: math.max(1, image.width * scale),
                height: math.max(1, image.height * scale),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final name = _fileName(file.name);
    final ext = path.extension(name).replaceFirst('.', '').toUpperCase();
    final kind = file.text
        ? '文本'
        : ext.isEmpty
        ? '文件'
        : '$ext 文件';
    final actions = TextButton.styleFrom(
      foregroundColor: _fileAction,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      minimumSize: Size(0, MediaQuery.sizeOf(context).width<650 ? 44 : 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: const TextStyle(fontFamily:dreamActionFont,fontFamilyFallback:dreamFonts,fontSize: 12, fontWeight: FontWeight.w600),
    );
    final links = Wrap(
      spacing: 2,
      children: [
        if (_inlineImage(file) || file.text)
          TextButton(
            style: actions,
            onPressed: _busy ? null : () => _open(preview: true),
            child: Text(file.longMessage ? '展开全文' : '预览'),
          ),
        if (_canSave)
          TextButton.icon(
            style: actions,
            onPressed: _busy ? null : () => _open(preview: false),
            icon: const Icon(Icons.file_download_outlined, size: 16),
            label: const Text('另存为'),
          ),
        if (!_canSave && !file.text && !file.image)
          const Text(
            '请在电脑端另存',
            style: TextStyle(color: workspaceSubtle, fontSize: 12),
          ),
      ],
    );
    final filename = Tooltip(
      message: name,
      child: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontWeight: file.image ? FontWeight.w400 : FontWeight.w600,
          color: file.image ? workspaceSubtle : moonlight,
          fontSize: file.image ? 11 : 14,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 416),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (file.longMessage)
              links
            else if (_inlineImage(file)) ...[
              _picture(name),
              LayoutBuilder(
                builder: (_, box) {
                  final narrow = box.maxWidth < 272;
                  final size = Text(
                    file.size,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: workspaceSubtle,
                      fontSize: 11,
                    ),
                  );
                  return Row(
                    children: [
                      Expanded(
                        child: narrow
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [filename, size],
                              )
                            : filename,
                      ),
                      if (!narrow) ...[const SizedBox(width: 6), size],
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: box.maxWidth * .59,
                        ),
                        child: links,
                      ),
                    ],
                  );
                },
              ),
            ] else
              Container(
                decoration: BoxDecoration(
                  color: _fileSurface,
                  border: Border.all(color: const Color(0xff383942)),
                  borderRadius: BorderRadius.circular(9),
                ),
                padding: const EdgeInsets.fromLTRB(11, 10, 8, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          file.text
                              ? Icons.description_outlined
                              : Icons.insert_drive_file_outlined,
                          color: _fileAction,
                          size: 26,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              filename,
                              const SizedBox(height: 2),
                              Text(
                                '$kind · ${file.size}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: workspaceSubtle,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    Align(alignment: Alignment.centerRight, child: links),
                  ],
                ),
              ),
            if (_busy && ModalRoute.isCurrentOf(context) == true)
              const LinearProgressIndicator(
                minHeight: 2,
                color: _fileAction,
                backgroundColor: _fileSurface,
              ),
            if (_saved)
              const Text(
                '文件已保存',
                style: TextStyle(color: _fileAction, fontSize: 12),
              ),
            if (_error != null)
              Text(
                _error!,
                style: const TextStyle(color: dreamCoral, fontSize: 12),
              ),
          ],
        ),
      ),
    );
  }
}

/// A pasted screenshot is held only by the draft. Reuse the same bounded
/// decoder as received attachments and release it immediately on removal.
class DraftThumbnail extends StatefulWidget {
  const DraftThumbnail({super.key, required this.attachment});
  final ChatAttachment attachment;
  @override
  State<DraftThumbnail> createState() => _DraftThumbnailState();
}

class _DraftThumbnailState extends State<DraftThumbnail> {
  ui.Image? image;
  @override
  void initState() {
    super.initState();
    if (!RegExp(
          r'\.(png|jpe?g|gif|bmp|webp|avif|heic)$',
          caseSensitive: false,
        ).hasMatch(widget.attachment.name) ||
        widget.attachment.length > 16 * 1024 * 1024) {
      return;
    }
    _ImageQueue.add(() async {
      if (!mounted) return;
      try {
        final attachment = widget.attachment;
        final bytes = BytesBuilder(copy: false);
        await for (final block in attachment.openRead()) {
          if (!mounted || bytes.length + block.length > attachment.length) {
            return;
          }
          bytes.add(block);
        }
        final frame = await _firstFrame(bytes.takeBytes(), 112);
        if (!mounted) {
          frame.image.dispose();
          return;
        }
        setState(() => image = frame.image);
      } catch (_) {
        // A file can still be shared without an inline preview.
      }
    });
  }

  @override
  void dispose() {
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 36,
    child: image == null
        ? const Icon(
            Icons.insert_drive_file_outlined,
            color: _fileAction,
            size: 24,
          )
        : ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: RawImage(image: image, fit: BoxFit.cover),
          ),
  );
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
  bool _animated = false;

  @override
  void initState() {
    super.initState();
    if (widget.file.image) {
      _decodeImage();
    } else {
      try {
        final value = utf8.decode(widget.data);
        if (value.contains('\x00')) throw const FormatException();
        _text = value;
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
    if (_animated && _image!=null) {
      unawaited(ResizeImage.resizeIfNeeded(_image!.width,null,MemoryImage(widget.data)).evict());
    }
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
      return const Center(child: CircularProgressIndicator(color: _fileAction));
    }
    return InteractiveViewer(
      maxScale: 8,
      child: _animated?Image.memory(widget.data,fit:BoxFit.contain,cacheWidth:_image!.width,
        gaplessPlayback:true,errorBuilder:(_,_,_)=>RawImage(image:_image,fit:BoxFit.contain)):
        RawImage(image: _image, fit: BoxFit.contain),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hint = _image != null
        ? (_animated ? '动图 · 滚轮或双指缩放' : '滚轮或双指缩放')
        : widget.file.size;
    return Dialog(
      backgroundColor: _fileSurface,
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
                  const CloseButton(color: workspaceSubtle),
                ],
              ),
            ),
            Expanded(
              child: ColoredBox(
                color: const Color(0xff18191e),
                child: _content(),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      hint,
                      style: const TextStyle(
                        color: workspaceSubtle,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  if (_text != null)
                    TextButton(
                      onPressed: () => _copyText(context, _text!),
                      child: const Text('复制全文'),
                    ),
                  if (_canSave)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(context, true),
                      style: TextButton.styleFrom(foregroundColor: _fileAction),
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
