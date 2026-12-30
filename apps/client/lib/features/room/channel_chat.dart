import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/api_client.dart';
import '../../core/models.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'attachment_view.dart';

class ChannelChat extends StatefulWidget {
  const ChannelChat({
    super.key,
    required this.client,
    required this.channel,
    this.title = '频道聊天',
    this.self,
  });
  final SpaceClient client;
  final String channel, title;
  final String? self;
  @override
  State<ChannelChat> createState() => _ChannelChatState();
}

class _ChannelChatState extends State<ChannelChat> {
  final _messages = SplayTreeMap<int, SpaceMessage>();
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  Timer? _timer;
  bool _more = false,
      _polling = false,
      _older = false,
      _sending = false,
      _done = false,
      _denied = false;
  String? _sendError, _refreshError;
  int? _lastReceived;
  bool _muted = false;
  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool _lost(Object e) {
    if (e is! ApiException || ![401, 403, 404].contains(e.statusCode)) {
      return false;
    }
    _messages.clear();
    _timer?.cancel();
    _denied = true;
    _more = false;
    _refreshError = '已无法访问这个频道';
    return true;
  }

  Future<void> _refresh({bool older = false}) async {
    if (!mounted || _denied || (older ? _older : _polling)) return;
    if (older) {
      setState(() => _older = true);
    } else {
      _polling = true;
    }
    final initial = _lastReceived == null;
    final after = older ? null : _lastReceived;
    try {
      final page = await widget.client.history(
        widget.channel,
        before: older ? _messages.firstKey() : null,
        after: after,
      );
      if (!mounted || _denied) return;
      for (final m in page.messages) {
        _messages[m.id] = m;
      }
      if (initial || older) _more = page.more;
      if (!older) {
        // Backfill can arrive after a newer poll. Only a forward poll can
        // change the composer, including when no messages have arrived.
        if (_muted != page.textMuted) {
          _muted = page.textMuted;
          _sendError = null;
          if (_muted) _focus.unfocus();
        }
        // A local send can arrive before another person's earlier message.
        // Only advance the cursor after an ordered server page.
        _lastReceived = page.messages.lastOrNull?.id ?? after;
      }
      _refreshError = null;
    } catch (e) {
      if (mounted && !_lost(e)) _refreshError = '消息同步失败，正在重试';
    } finally {
      if (mounted) {
        setState(() {
          if (older) {
            _older = false;
          } else {
            _done = true;
            _polling = false;
          }
        });
      }
    }
  }

  Future<void> _send({bool image = false, bool file = false}) async {
    if (_sending || _denied || _muted) return;
    final draft = _text.text;
    if (!file && draft.trim().isEmpty) return;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    try {
      late final SpaceMessage msg;
      if (file) {
        final picked = await openFile(
          acceptedTypeGroups: image
              ? const [
                  XTypeGroup(
                    label: '图片',
                    extensions: ['jpg', 'jpeg', 'png', 'gif', 'webp'],
                    uniformTypeIdentifiers: ['public.image'],
                    mimeTypes: ['image/*'],
                  ),
                ]
              : const [],
        );
        if (picked == null || !mounted || _denied || _muted) return;
        final size = await picked.length();
        if (size <= 0 || size > TuoMengApiClient.attachmentLimit) {
          throw const FormatException('请选取不超过 10 MB 的非空文件');
        }
        final builder = BytesBuilder(copy: false);
        await for (final part in picked.openRead()) {
          if (!mounted || _denied || _muted) return;
          if (builder.length + part.length > TuoMengApiClient.attachmentLimit) {
            throw const FormatException('文件不能超过 10 MB');
          }
          builder.add(part);
        }
        if (!mounted || _denied || _muted) return;
        msg = await widget.client.upload(
          widget.channel,
          picked.name,
          builder.takeBytes(),
        );
      } else {
        msg = await widget.client.post(widget.channel, draft.trim());
      }
      if (!mounted || _denied) return;
      _messages[msg.id] = msg;
      if (!file && _text.text == draft) _text.clear();
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _focus.requestFocus();
      unawaited(_refresh());
    } catch (e) {
      if (mounted) {
        // A text mute is not a membership revocation.
        _sendError = e is FormatException ? e.message : spaceError(e);
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  String _when(DateTime t) {
    final now = DateTime.now();
    String pad(int n) => n.toString().padLeft(2, '0');
    final day = DateUtils.isSameDay(now, t)
        ? ''
        : t.year == now.year
        ? '${t.month}/${t.day} '
        : '${t.year}/${t.month}/${t.day} ';
    return '$day${pad(t.hour)}:${pad(t.minute)}';
  }

  Widget _item(SpaceMessage m) {
    final mine = m.author == widget.self;
    return Padding(
      key: ValueKey(m.id),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DreamAvatar(m.name, size: 29),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        m.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                          color: mine ? dreamMint : dreamLilac,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _when(m.at),
                      style: const TextStyle(fontSize: 11, color: starlight),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (m.text.isNotEmpty)
                  SelectableText(
                    m.text,
                    style: const TextStyle(
                      fontSize: 14,
                      height: 1.45,
                      color: moonlight,
                    ),
                  ),
                if (m.file case final file?)
                  SharedFileTile(
                    key: ValueKey(file.id),
                    client: widget.client,
                    channel: widget.channel,
                    file: file,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final messages = _messages.values.toList(growable: false);
    final reason = _sendError ?? _refreshError;
    return LayoutBuilder(
      builder: (context, box) {
        final small = box.maxHeight < 265;
        final tiny = box.maxHeight < 185;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!small && widget.title.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(15, 14, 12, 3),
                child: Text(
                  widget.title,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 16,
                  ),
                ),
              ),
            if (!tiny || box.maxHeight >= 90)
              Padding(
                padding: EdgeInsets.fromLTRB(14, small ? 3 : 0, 10, 6),
                child: const Text(
                  '长期保存 · 有频道权限的新老成员均可查看历史',
                  style: TextStyle(color: starlight, fontSize: 11),
                ),
              ),
            if (_sending) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: messages.isEmpty
                  ? Center(
                      child: !_done
                          ? const CircularProgressIndicator()
                          : Text(
                              _denied ? '已停止同步' : '还没有消息，来打个招呼吧',
                              style: const TextStyle(
                                color: starlight,
                                fontSize: 13,
                              ),
                            ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      key: const Key('channel_history'),
                      findChildIndexCallback: (key) {
                        if (key is! ValueKey<int>) return null;
                        final index = messages.indexWhere(
                          (m) => m.id == key.value,
                        );
                        return index < 0 ? null : messages.length - index - 1;
                      },
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      itemCount: messages.length + (_more ? 1 : 0),
                      itemBuilder: (context, i) => i == messages.length
                          ? TextButton(
                              onPressed: _older
                                  ? null
                                  : () => _refresh(older: true),
                              child: Text(_older ? '加载中…' : '加载更早的消息'),
                            )
                          : _item(messages[messages.length - i - 1]),
                    ),
            ),
            if (reason != null && (!tiny || _denied))
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 3,
                ),
                child: Text(
                  reason,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: dreamCoral, fontSize: 12),
                ),
              ),
            if (!_denied && !_muted && tiny)
              Row(
                children: [
                  IconButton(
                    tooltip: '发送文件',
                    onPressed: _sending ? null : () => _send(file: true),
                    icon: const Icon(Icons.attach_file_rounded, size: 19),
                  ),
                  Expanded(
                    child: TextField(
                      key: const Key('chat_input_field'),
                      controller: _text,
                      focusNode: _focus,
                      inputFormatters: [LengthLimitingTextInputFormatter(2000)],
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText: '消息长期保存',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('chat_send_button'),
                    tooltip: '发送',
                    onPressed: _sending ? null : () => _send(),
                    icon: const Icon(Icons.send_rounded, size: 19),
                  ),
                ],
              )
            else if (!_denied && !_muted)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: nightLine),
                    color: nightBase,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    children: [
                      TextField(
                        key: const Key('chat_input_field'),
                        controller: _text,
                        focusNode: _focus,
                        inputFormatters: [
                          LengthLimitingTextInputFormatter(2000),
                        ],
                        minLines: 1,
                        maxLines: small ? 1 : 3,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        style: const TextStyle(fontSize: 14),
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: '给频道发消息',
                          filled: false,
                          contentPadding: EdgeInsets.fromLTRB(12, 10, 12, 6),
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                        ),
                      ),
                      Row(
                        children: [
                          IconButton(
                            tooltip: '发送图片',
                            onPressed: _sending
                                ? null
                                : () => _send(file: true, image: true),
                            icon: const Icon(
                              Icons.image_outlined,
                              size: 20,
                              color: starlight,
                            ),
                          ),
                          IconButton(
                            tooltip: '发送文件，最大 10 MB',
                            onPressed: _sending
                                ? null
                                : () => _send(file: true),
                            icon: const Icon(
                              Icons.attach_file_rounded,
                              size: 20,
                              color: starlight,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: '发送',
                            key: const Key('chat_send_button'),
                            onPressed: _sending ? null : () => _send(),
                            icon: const Icon(
                              Icons.send_rounded,
                              size: 20,
                              color: dreamMint,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            if (!_denied && _muted)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  '已被文字禁言，仍可查看聊天记录。',
                  style: TextStyle(color: starlight, fontSize: 13),
                ),
              ),
          ],
        );
      },
    );
  }
}
