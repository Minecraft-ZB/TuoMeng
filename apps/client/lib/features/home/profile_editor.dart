import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../core/api_client.dart';
import '../../core/models.dart';
import '../../core/portraits.dart';
import '../dream_ui.dart';

/// Picking a file is local only. Nothing leaves the device before Save.
Future<Uint8List?> choosePortrait() async {
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(
        label: '头像图片',
        extensions: [
          'jpg',
          'jpeg',
          'png',
          'webp',
          'gif',
          'bmp',
          'avif',
          'tif',
          'tiff',
          'jfif',
        ],
        mimeTypes: ['image/*'],
        uniformTypeIdentifiers: ['public.image'],
      ),
    ],
  );
  if (file == null) return null;
  final length = await file.length();
  if (length <= 0 || length > TuoMengApiClient.avatarLimit) {
    throw const FormatException('请选择一张不超过 10 MB 的图片。');
  }
  final bytes = await file.readAsBytes();
  if (bytes.length != length) throw const FormatException('文件已变化，请重新选择。');
  return bytes;
}

class ProfileEditor extends StatefulWidget {
  const ProfileEditor({
    super.key,
    required this.name,
    required this.photo,
    required this.server,
    required this.saveName,
    required this.savePhoto,
    this.pick = choosePortrait,
  });
  final String name;
  final Portrait? photo;
  final bool server;
  final Future<void> Function(String) saveName;
  final Future<void> Function(Uint8List?) savePhoto;
  final Future<Uint8List?> Function() pick;
  @override
  State<ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<ProfileEditor> {
  late final _name = TextEditingController(text: widget.name);
  Uint8List? _pending;
  bool _changed = false, _saving = false, _picking = false, _preview = false;
  bool _photoSaved = false;
  String? _error;
  int get _limit => widget.server ? 40 : 24;
  bool get _nameChanged => _name.text.trim() != widget.name;
  bool get _busy => _picking || _saving;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  // Check dimensions before asking the platform to allocate decoded frames.
  // TIFF/AVIF may only be readable by the server on some phones.
  Future<bool> _canPreview(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      return descriptor.width * descriptor.height <= 4096 * 4096;
    } catch (_) {
      return false;
    } finally {
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  Future<void> _choose() async {
    if (_busy) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      final image = await widget.pick();
      if (image == null || !mounted) return;
      final preview = await _canPreview(image);
      if (!mounted) return;
      _pending = image;
      _preview = preview;
      _changed = true;
    } on FormatException catch (e) {
      _error = e.message;
    } catch (_) {
      _error = '无法打开图片，请换一张或检查读取权限。';
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _save() async {
    if (_busy) return;
    final name = _name.text.trim();
    if (name.isEmpty || name.runes.length > _limit) {
      setState(() => _error = '请输入 1 到 $_limit 个字。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_changed) {
        await widget.savePhoto(_pending);
        if (!mounted) return;
        _changed = false;
        _photoSaved = true;
      }
      if (_nameChanged) await widget.saveName(name);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      final message = switch (e) {
        ApiException() => e.displayMessage,
        FormatException() => e.message,
        _ => '保存失败，请稍后重试。',
      };
      if (mounted) {
        setState(() {
          _error = _photoSaved ? '头像已保存。$message' : message;
          _saving = false;
        });
      }
    }
  }

  Widget _picture() {
    final image = _pending;
    final original = !_changed && !_photoSaved ? widget.photo : null;
    final placeholder = DreamAvatar(
      _name.text.trim(),
      photo: original,
      size: 88,
    );
    const selected = ColoredBox(
      color: channelBase,
      child: Icon(Icons.image_outlined, size: 37, color: dreamMint),
    );
    return Semantics(
      button: true,
      label: '选择头像',
      child: InkWell(
        onTap: _busy ? null : _choose,
        borderRadius: BorderRadius.circular(48),
        child: Stack(
          children: [
            SizedBox.square(
              dimension: 88,
              child: ClipRRect(borderRadius:BorderRadius.circular(widget.server?26:44),
                child: image == null
                    ? placeholder
                    : !_preview
                    ? selected
                    : Image.memory(
                        image,
                        fit: BoxFit.cover,
                        cacheWidth: 256,
                        errorBuilder: (_, _, _) => selected,
                      ),
              ),
            ),
            const Positioned(
              right: 0,
              bottom: 0,
              child: CircleAvatar(
                radius: 14,
                backgroundColor: dreamMint,
                child: Icon(
                  Icons.photo_camera_rounded,
                  size: 16,
                  color: nightBase,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      title: Text(widget.server ? '服务器名称与头像' : '编辑个人资料'),
      content: SizedBox(
        width: 374,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 4),
            _picture(),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                TextButton(
                  key: const Key('select_photo'),
                  onPressed: _busy ? null : _choose,
                  child: Text(_picking ? '正在读取…' : '更换头像'),
                ),
                if (_pending != null ||
                    (widget.photo != null && !_changed && !_photoSaved))
                  TextButton(
                    key: const Key('clear_photo'),
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                            _pending = null;
                            _changed = widget.photo != null || _photoSaved;
                            _error = null;
                          }),
                    child: const Text('移除头像'),
                  ),
              ],
            ),
            Text(
              _pending != null && !_preview
                  ? '已选图片，本机无法预览。保存时将检查格式。'
                  : _pending != null
                  ? '已选择新头像，保存后同步到其他设备。'
                  : '支持 JPG、PNG、动态 GIF、WebP 等，最大 10 MB',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, color: starlight),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _name,
              enabled: !_busy,
              key: Key(widget.server ? 'server_name_field' : 'rename_field'),
              textInputAction: TextInputAction.done,
              onSubmitted:(_) {
                if(!_busy && (_changed || _nameChanged) && _name.value.composing.isCollapsed) unawaited(_save());
              },
              onChanged: (_) => setState(() => _error = null),
              decoration: InputDecoration(
                labelText: widget.server ? '服务器名称' : '昵称',
                counterText: '${_name.text.trim().runes.length} / $_limit',
                border: const OutlineInputBorder(),
              ),
            ),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: dreamCoral)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () => Navigator.of(context).pop(_photoSaved),
          child: Text(_photoSaved ? '关闭' : '取消'),
        ),
        FilledButton(
          key: const Key('save_profile'),
          onPressed: _busy || (!_changed && !_nameChanged) ? null : _save,
          child: Text(_saving ? '正在保存…' : '保存'),
        ),
      ],
    ),
  );
}
