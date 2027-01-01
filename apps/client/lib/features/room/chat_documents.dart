part of 'attachment_view.dart';

// Restrict automatic image decoding, never transport. Full originals can be
// saved even if a bitmap exceeds the in-process decoder's memory budget.
bool _inlineImage(SharedFile file) =>
    file.image && file.bytes <= 32 * 1024 * 1024;
const _mobileSave = MethodChannel('tuomeng/chat_save');

Future<void> _copyText(BuildContext context, String text) async {
  String message;
  try {
    await Clipboard.setData(ClipboardData(text: text));
    message = '已复制全文';
  } catch (_) {
    message = '系统剪贴板无法容纳全文，请另存原件。';
  }
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(message)));
  }
}

Stream<List<int>> _contentOf(SharedFileTile source) async* {
  if (source.file.bytes <= 128 * 1024) {
    yield await source.client.download(source.channel, source.file);
  } else {
    yield* source.client.downloadStream(source.channel, source.file);
  }
}

Future<void> _writeComplete(
  File path,
  SharedFileTile source,
  bool Function() active,
) async {
  final output = await path.open(mode: FileMode.write);
  try {
    await for (final bytes in _contentOf(source)) {
      if (!active()) throw const FormatException('读取已取消');
      await output.writeFrom(bytes);
    }
    await output.flush();
  } finally {
    await output.close();
  }
}

Future<bool> _saveDocument(
  SharedFileTile source,
  String name,
  bool Function() active,
) async {
  if (Platform.isAndroid) {
    final selected = await _mobileSave.invokeMethod<bool>('select', name);
    if (selected != true) return false;
    var complete = false;
    try {
      if (!active()) return false;
      await for (final block in _contentOf(source)) {
        if (!active()) return false;
        await _mobileSave.invokeMethod<void>(
          'write',
          block is Uint8List ? block : Uint8List.fromList(block),
        );
      }
      complete = active();
    } finally {
      await _mobileSave.invokeMethod<void>(complete ? 'finish' : 'cancel');
    }
    return complete;
  }

  final target = await getSaveLocation(suggestedName: name);
  if (target == null || !active()) return false;
  // Keep any existing destination intact on an interrupted download.
  final temp = await File(target.path).parent.createTemp('.tuomeng-');
  final partial = File(path.join(temp.path, 'download.part'));
  try {
    await _writeComplete(partial, source, active);
    if (!active()) return false;
    await partial.rename(target.path);
    return true;
  } finally {
    if (await partial.exists()) await partial.delete();
    await temp.delete();
  }
}

class _TextDocument extends StatefulWidget {
  const _TextDocument({required this.source, required this.active});
  final SharedFileTile source;
  final bool Function() active;
  @override
  State<_TextDocument> createState() => _TextDocumentState();
}

// Preserve one message and one copy operation, but only lay out the current
// page. Both sides of each page use the same UTF-8 boundary rule.
class _TextDocumentState extends State<_TextDocument> {
  static const _page = 32768;
  String? _text, _error;
  int _index = 0;
  bool _busy = true;
  File? _file;
  Directory? _folder;
  int get _pages => (widget.source.file.bytes + _page - 1) ~/ _page;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _remove() async {
    final file = _file;
    final folder = _folder;
    _file = null;
    _folder = null;
    try {
      if (file != null && await file.exists()) await file.delete();
      if (folder != null) await folder.delete();
    } on FileSystemException {
      // The temporary directory may have already been cleared by the OS.
    }
  }

  @override
  void dispose() {
    if (!_busy) unawaited(_remove());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      _folder = await Directory.systemTemp.createTemp('tuomeng-text-');
      final file = _file = File(path.join(_folder!.path, 'document'));
      if (!mounted) return;
      await _writeComplete(
        file,
        widget.source,
        () => mounted && widget.active(),
      );
      if (mounted) await _show(0);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e is ApiException ? e.displayMessage : '无法读取全文，请重新打开。';
        });
      }
    } finally {
      if (!mounted) await _remove();
    }
  }

  Future<void> _show(int page) async {
    setState(() => _busy = true);
    try {
      final start = page * _page;
      final end = math.min(start + _page + 3, widget.source.file.bytes);
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in _file!.openRead(start, end)) {
        bytes.add(chunk);
      }
      final data = bytes.takeBytes();
      int boundary(int at) {
        while (at < data.length && data[at] & 0xc0 == 0x80) {
          at++;
        }
        return at;
      }

      final a = boundary(0), b = boundary(math.min(_page, data.length));
      // Prefix a sentinel so a U+FEFF in the middle is not stripped as BOM.
      final value = utf8.decode([32, ...data.getRange(a, b)]).substring(1);
      if (value.contains('\x00')) throw const FormatException();
      if (mounted) {
        setState(() {
          _text = value;
          _index = page;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法按 UTF-8 文本预览此文件。');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      } else {
        await _remove();
      }
    }
  }

  Future<void> _copy() async {
    if (widget.source.file.bytes>16*1024*1024) {
      final full=await showDialog<bool>(context:context,builder:(d)=>AlertDialog(
        title:const Text('复制大段文字'),content:Text('全文共 ${widget.source.file.size}，一次复制会占用较多内存。也可以复制当前页或另存原件。'),
        actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('取消')),
          TextButton(onPressed:()=>Navigator.pop(d,false),child:const Text('仅复制本页')),
          TextButton(onPressed:()=>Navigator.pop(d,true),child:const Text('复制全文'))]));
      if(!mounted || full==null)return;
      if(!full){
        if(_text!=null)await _copyText(context,_text!);
        return;
      }
    }
    setState(() => _busy = true);
    try {
      final text = await _file!.readAsString();
      if (mounted && widget.active()) await _copyText(context, text);
    } catch (_) {
      if (mounted) setState(() => _error = '无法复制全文，请另存原件。');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      } else {
        await _remove();
      }
    }
  }

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: _fileSurface,
    insetPadding: const EdgeInsets.all(14),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 900, maxHeight: 760),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 14),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.source.file.longMessage
                        ? '消息全文'
                        : _fileName(widget.source.file.name),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: moonlight),
                  ),
                ),
                const CloseButton(color: workspaceSubtle),
              ],
            ),
          ),
          Expanded(
            child: _error != null
                ? Center(child: Text(_error!))
                : _busy
                ? const Center(child: CircularProgressIndicator())
                : SingleChildScrollView(
                    key: ValueKey(_index),
                    padding: const EdgeInsets.all(14),
                    child: SelectableText(
                      _text!,
                      style: const TextStyle(color: moonlight, height: 1.5),
                    ),
                  ),
          ),
          if (!_busy)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.center,
              children: [
                if (_error == null) ...[
                  IconButton(
                    tooltip: '上一页',
                    onPressed: _index > 0 ? () => _show(_index - 1) : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text('${_index + 1} / $_pages'),
                  IconButton(
                    tooltip: '下一页',
                    onPressed: _index + 1 < _pages
                        ? () => _show(_index + 1)
                        : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                  TextButton(onPressed: _copy, child: const Text('复制全文')),
                ],
                if (_canSave)
                  TextButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('另存原件'),
                  ),
              ],
            ),
        ],
      ),
    ),
  );
}
