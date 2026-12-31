import 'dart:async';
import 'dart:collection';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/models.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'attachment_view.dart';
import 'chat_paste.dart';
import 'message_text.dart';

const _composerColor = Color(0xff33343e);
const _highlight = Color(0xffb6b9ff);

class ChannelChat extends StatefulWidget {
  const ChannelChat({
    super.key,
    required this.client,
    required this.channel,
    this.title = '频道聊天',
    this.self,
    this.channelName,
    this.authors = const {},
  });
  final SpaceClient client;
  final String channel, title;
  final String? self, channelName;
  final Map<String, SpaceMember> authors;
  @override
  State<ChannelChat> createState() => _ChannelChatState();
}

class _ChannelChatState extends State<ChannelChat> {
  late ChannelImages _images;
  final _messages = SplayTreeMap<int, SpaceMessage>();
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  List<SpaceMessage>? _dragRows;
  int? _dragPointer;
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
    _images = ChannelImages(widget.client, widget.channel, widget.self);
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _images.dispose();
    _clearFiles();
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool _lost(Object e) {
    if (e is! ApiException || ![401, 403, 404].contains(e.statusCode)) {
      return false;
    }
    _images.dispose(denied: true);
    _messages.clear();
    _dragRows = null;
    _dragPointer = null;
    _draftGeneration++;
    _clearFiles();
    _text.clear();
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
    final scope = _images;
    final initial = _lastReceived == null;
    final after = older ? null : _lastReceived;
    try {
      final page = await widget.client.history(
        widget.channel,
        before: older ? _messages.firstKey() : null,
        after: after,
      );
      if (!mounted || _denied || !identical(scope, _images)) return;
      for (final m in page.messages) {
        _messages[m.id] = m;
      }
      if (initial || older) _more = page.more;
      if (!older) {
        // Backfill can arrive after a newer poll. Only a forward poll can
        // change the composer, including when no messages have arrived.
        if (_muted != page.textMuted) {
          if (!_muted && page.textMuted) {
            _draftGeneration++;
            _clearFiles();
          }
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
      if (mounted && identical(scope, _images) && !_lost(e)) {
        _refreshError = '消息同步失败，正在重试';
      }
    } finally {
      if (mounted && identical(scope, _images)) {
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

  final _pending = <ChatAttachment>[];
  double? _progress;
  void _clearFiles() {
    for (final item in _pending) {
      unawaited(item.release());
    }
    _pending.clear();
  }

  bool _reading = false;
  bool get _editable => mounted && !_denied && !_muted;
  int _draftGeneration = 0;

  bool _current(int generation) => _editable && generation == _draftGeneration;

  @override
  void didUpdateWidget(ChannelChat oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A renewed login can replace the client while the same channel is open.
    _images.client = widget.client;
    // Workspace normally keys this state by account/server/channel. Also
    // protect embedded uses when a channel changes during a native read.
    if (oldWidget.channel != widget.channel ||
        oldWidget.self != widget.self ||
        oldWidget.client.id != widget.client.id) {
      _images.dispose();
      _images = ChannelImages(widget.client, widget.channel, widget.self);
      _messages.clear();
      _dragRows = null;
      _dragPointer = null;
      _lastReceived = null;
      _denied = _more = _done = _muted = _older = _polling = false;
      _timer?.cancel();
      _timer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => unawaited(_refresh()),
      );
      unawaited(_refresh());
      _draftGeneration++;
      _text.clear();
      _clearFiles();
      _sendError = null;
    }
  }

  void _stage(List<ChatAttachment> files) {
    if (!_editable || _sending) return;
    final accepted = ChatAttachment.validate(_pending, files);
    setState(() {
      _pending.addAll(accepted);
      _sendError = null;
    });
    _focus.requestFocus();
  }

  void _insert(KeyboardInsertedContent content) {
    if (!_editable || _sending || _reading) return;
    if (!content.hasData && Uri.tryParse(content.uri)?.scheme == 'content') {
      unawaited(_read(() => ChatAttachment.read(uri: content.uri)));
      return;
    }
    try {
      _stage([ChatAttachment.inserted(content)]);
    } on FormatException catch (e) {
      setState(() => _sendError = e.message);
    }
  }

  Future<void> _read(Future<List<ChatAttachment>> Function() load) async {
    if (!_editable || _reading || _sending) return;
    final generation = _draftGeneration;
    setState(() {
      _reading = true;
      _sendError = null;
    });
    try {
      final files = await load();
      if (files.isEmpty) return;
      var staged = false;
      try {
        if (!_current(generation)) return;
        _stage(files);
        staged = true;
      } finally {
        if (!staged) {
          for (final item in files) {
            unawaited(item.release());
          }
        }
      }
    } catch (e) {
      if (_current(generation)) {
        setState(
          () => _sendError = e is FormatException ? e.message : '未能读取附件，请重新选择。',
        );
      }
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _paste() {
    final generation = _draftGeneration;
    return _read(() async {
      final files = await ChatAttachment.read();
      if (!_current(generation) || files.isNotEmpty) return files;
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!_current(generation)) return [];
      if (text == null || text.isEmpty) {
        throw const FormatException('剪贴板里没有可粘贴的内容。');
      }
      final old = _text.value;
      final selection = old.selection.isValid
          ? old.selection
          : TextSelection.collapsed(offset: old.text.length);
      final value = old
          .copyWith(
            selection: TextSelection.collapsed(offset: selection.end),
            composing: TextRange.empty,
          )
          .replaced(selection, text);
      _text.value = value;
      _focus.requestFocus();
      return [];
    });
  }

  Widget _selectionMenu(BuildContext context, EditableTextState state) {
    final buttons = state.contextMenuButtonItems;
    final paste = ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      label: '粘贴',
      onPressed: () {
        state.hideToolbar(false);
        unawaited(_paste());
      },
    );
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: [
        if (!buttons.any((b) => b.type == ContextMenuButtonType.paste)) paste,
        for (final b in buttons)
          b.type == ContextMenuButtonType.paste ? paste : b,
      ],
    );
  }

  Future<void> _pick(bool image) => _read(() async {
    final picked = await openFiles(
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
    if (!_editable) return [];
    return [
      for (final file in picked)
        ChatAttachment.source(file.name, await file.length(), picked: file),
    ];
  });

  Future<void> _send() async {
    final draft = _text.text;
    if (!_editable ||
        !_done ||
        _sending ||
        _reading ||
        (_pending.isEmpty && draft.trim().isEmpty)) {
      return;
    }
    final generation = _draftGeneration;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    try {
      // Only dequeue acknowledged uploads. A failure leaves the draft and
      // the unsent tail intact, without duplicating earlier files on retry.
      while (_pending.isNotEmpty && _current(generation)) {
        final file = _pending.first;
        final msg = file.bytes != null && file.length <= 512 * 1024
            ? await widget.client.upload(widget.channel, file.name, file.bytes!)
            : await widget.client.uploadStream(
                widget.channel,
                file.name,
                file.openRead(),
                file.length,
                active: () => _current(generation),
                progress: (sent) {
                  if (_current(generation)) {
                    setState(() => _progress = sent / file.length);
                  }
                },
              );
        if (!_current(generation)) return;
        unawaited(file.release());
        setState(() {
          _messages[msg.id] = msg;
          _pending.removeAt(0);
          _progress = null;
        });
      }
      if (draft.trim().isNotEmpty && _current(generation)) {
        final msg = await widget.client.post(widget.channel, draft);
        if (!_current(generation)) return;
        _messages[msg.id] = msg;
        if (_text.text == draft) _text.clear();
      }
      if (!_current(generation)) return;
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _focus.requestFocus();
      unawaited(_refresh());
    } catch (e) {
      if (_current(generation)) {
        _sendError = e is FormatException ? e.message : spaceError(e);
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _progress = null;
        });
      }
    }
  }

  Widget _attachments() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
    child: SizedBox(
      height: _pending.length.clamp(1, 3) * 58.0,
      child: ListView.builder(
        primary: false,
        itemCount: _pending.length,
        itemBuilder: (_, index) {
          final item = _pending[index];
          return Container(
            key: ObjectKey(item),
            margin: const EdgeInsets.only(bottom: 3),
            padding: const EdgeInsets.only(left: 7),
            decoration: BoxDecoration(
              color: _composerColor,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(
              children: [
                DraftThumbnail(attachment: item),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          color: moonlight,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        _sending && index == 0
                            ? '正在发送 ${_progress == null ? '' : '${(_progress! * 100).floor()}%'} · 还剩 ${_pending.length} 个'
                            : '待发送 · ${(item.length / 1024).ceil()} KB',
                        style: const TextStyle(
                          color: workspaceSubtle,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '移除附件',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: _sending
                      ? null
                      : () => setState(() {
                          _pending.remove(item);
                          unawaited(item.release());
                          _sendError = null;
                        }),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );

  String _clock(DateTime t) {
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${pad(t.hour)}:${pad(t.minute)}';
  }

  String _day(DateTime t) {
    final now = DateTime.now();
    if (DateUtils.isSameDay(now, t)) return '今天';
    if (DateUtils.isSameDay(DateTime(now.year, now.month, now.day - 1), t)) {
      return '昨天';
    }
    return '${t.year == now.year ? '' : '${t.year}年'}${t.month}月${t.day}日';
  }

  Widget _message(List<SpaceMessage> messages, int index, bool compact) {
    final m = messages[index];
    final member = widget.authors[m.author];
    final displayName = member?.name ?? m.name;
    final prev = index == 0 ? null : messages[index - 1];
    final sameDay = prev != null && DateUtils.isSameDay(prev.at, m.at);
    // Keep consecutive posts separate selectable rows (including files). A
    // display name alone does not identify an author, even within one minute.
    final grouped =
        sameDay &&
        prev.author == m.author &&
        prev.name == m.name &&
        !m.at.isBefore(prev.at) &&
        m.at.difference(prev.at) < const Duration(minutes: 5);
    final showDay = !sameDay && (prev != null || !_more);
    final avatarSize = compact ? 31.0 : 36.0;
    final time = _clock(m.at);
    return Column(
      key: ValueKey(m.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showDay)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 3),
            child: Row(
              children: [
                const Expanded(child: Divider(height: 1, color: workspaceLine)),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(
                    _day(m.at),
                    style: const TextStyle(
                      fontSize: 11,
                      color: workspaceSubtle,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const Expanded(child: Divider(height: 1, color: workspaceLine)),
              ],
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 11 : 18,
            grouped ? 2 : 12,
            compact ? 10 : 16,
            1,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (grouped)
                SizedBox(
                  width: avatarSize,
                  height: 20,
                  child: Tooltip(
                    message: '$displayName · $time',
                    child: const ColoredBox(color: Colors.transparent),
                  ),
                )
              else
                DreamAvatar(
                  displayName,
                  size: avatarSize,
                  photo: member == null ? null : widget.client.portrait(member),
                ),
              SizedBox(width: compact ? 9 : 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!grouped) ...[
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                height: 1.25,
                                color: m.author == widget.self
                                    ? _highlight
                                    : moonlight,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            time,
                            style: const TextStyle(
                              fontSize: 11,
                              color: workspaceSubtle,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                    ],
                    if (m.file?.longMessage == true)
                      Text(
                        m.text,
                        maxLines: 8,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: moonlight, height: 1.4),
                      )
                    else if (m.text.isNotEmpty)
                      MessageText(
                        m.text,
                        style: TextStyle(
                          fontSize: compact ? 14 : 15,
                          height: 1.4,
                          color: const Color(0xffe2e3e9),
                        ),
                      ),
                    if (m.file case final file?)
                      SharedFileTile(
                        key: ValueKey(file.id),
                        images: _images,
                        client: widget.client,
                        channel: widget.channel,
                        file: file,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _welcome({required bool compact, required bool empty}) {
    final name = widget.channelName;
    return Padding(
      key: const Key('channel_welcome'),
      padding: EdgeInsets.fromLTRB(compact ? 12 : 18, 24, 14, empty ? 15 : 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (name != null) ...[
            CircleAvatar(
              radius: compact ? 22 : 28,
              backgroundColor: const Color(0xff3b3c47),
              child: Icon(
                Icons.tag_rounded,
                size: compact ? 28 : 35,
                color: moonlight,
              ),
            ),
            const SizedBox(height: 11),
            Text(
              '欢迎来到 #$name',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 20 : 24,
                height: 1.28,
                color: moonlight,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
          ],
          Text(
            empty ? '还没有消息，来打个招呼吧' : '这是频道的起点，消息和附件会长期保留。',
            style: const TextStyle(color: workspaceSubtle, fontSize: 13),
          ),
        ],
      ),
    );
  }

  void _endDrag(PointerEvent event) {
    if (event.pointer != _dragPointer) return;
    setState(() {
      _dragPointer = null;
      _dragRows = null;
    });
  }

  Widget _history(List<SpaceMessage> current, bool compact) {
    final messages = _dragRows ?? current;
    if (messages.isEmpty) {
      if (!_done) {
        return const Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2, color: _highlight),
          ),
        );
      }
      if (_denied) {
        return const Center(
          child: Text(
            '已停止同步',
            style: TextStyle(color: workspaceSubtle, fontSize: 13),
          ),
        );
      }
      if (_refreshError != null) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.bottomLeft,
        child: SingleChildScrollView(
          child: _welcome(compact: compact, empty: true),
        ),
      );
    }
    final positions = <int, int>{
      for (var i = 0; i < messages.length; i++)
        messages[i].id: messages.length - 1 - i,
    };
    // In a bottom-anchored list each incoming row moves older text. Keep
    // polling (including access revocations) but hold layout until mouse up.
    return Listener(
      onPointerDown: (event) {
        if (event.kind == PointerDeviceKind.mouse &&
            event.buttons == kPrimaryMouseButton) {
          _dragRows = messages;
          _dragPointer = event.pointer;
        }
      },
      onPointerUp: _endDrag,
      onPointerCancel: _endDrag,
      child: ListView.builder(
        key: const Key('channel_history'),
        reverse: true,
        controller: _scroll,
        findChildIndexCallback: (key) =>
            key is ValueKey<int> ? positions[key.value] : null,
        padding: const EdgeInsets.only(bottom: 10),
        itemCount:
            messages.length + (_more || widget.channelName != null ? 1 : 0),
        itemBuilder: (_, i) {
          if (i < messages.length) {
            return _message(messages, messages.length - i - 1, compact);
          }
          if (!_more) {
            return _welcome(compact: compact, empty: false);
          }
          return TextButton(
            onPressed: _older ? null : () => _refresh(older: true),
            child: Text(
              _older ? '加载中…' : '加载更早的消息',
              style: const TextStyle(color: _highlight),
            ),
          );
        },
      ),
    );
  }

  Widget _composer(BoxConstraints box) {
    final tiny = box.maxHeight < 135;
    final compact = box.maxWidth < 430;
    final hint = widget.channelName;
    final maySend = !_sending && !_reading && _done;
    final buttonSize = box.maxWidth < 260 || box.maxHeight < 80
        ? 36.0
        : compact
        ? 48.0
        : 40.0;
    final iconBounds = BoxConstraints.tightFor(
      width: buttonSize,
      height: buttonSize,
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 14,
        vertical: tiny ? 0 : 4,
      ),
      child: Material(
        color: _composerColor,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 1 : 4,
            vertical: tiny ? 0 : 3,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              SizedBox.square(
                dimension: buttonSize,
                child: PopupMenuButton<String>(
                  key: const Key('chat_attach_button'),
                  tooltip: '添加附件',
                  enabled: maySend,
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.add_circle_rounded,
                    color: Color(0xffc8cad4),
                    size: compact ? 26 : 22,
                  ),
                  color: channelBase,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  onSelected: (item) =>
                      item == 'paste' ? _paste() : _pick(item == 'image'),
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'paste',
                      child: Row(
                        children: [
                          Icon(Icons.content_paste_rounded, size: 19),
                          SizedBox(width: 10),
                          Text('从剪贴板粘贴'),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'image',
                      child: Row(
                        children: [
                          Icon(Icons.image_outlined, size: 19),
                          SizedBox(width: 10),
                          Text('发送图片'),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'file',
                      child: Row(
                        children: [
                          Icon(Icons.attach_file_rounded, size: 19),
                          SizedBox(width: 10),
                          Text('发送文件'),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Actions(
                  actions: {
                    PasteTextIntent: CallbackAction<PasteTextIntent>(
                      onInvoke: (_) {
                        unawaited(_paste());
                        return null;
                      },
                    ),
                  },
                  child: TextField(
                    key: const Key('chat_input_field'),
                    contextMenuBuilder: _selectionMenu,
                    contentInsertionConfiguration:
                        ContentInsertionConfiguration(
                          allowedMimeTypes: ChatAttachment.imageTypes.keys
                              .toList(growable: false),
                          onContentInserted: _insert,
                        ),
                    controller: _text,
                    focusNode: _focus,
                    minLines: 1,
                    maxLines: tiny
                        ? 1
                        : box.maxHeight < 240
                        ? 2
                        : 4,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _send(),
                    style: const TextStyle(
                      color: moonlight,
                      fontSize: 14,
                      height: 1.4,
                    ),
                    cursorColor: _highlight,
                    decoration: InputDecoration(
                      hintText: hint == null || box.maxWidth < 258
                          ? '给频道发消息'
                          : '发消息给 # $hint',
                      hintStyle: const TextStyle(
                        fontSize: 14,
                        color: workspaceSubtle,
                      ),
                      hintMaxLines: 1,
                      filled: false,
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: tiny ? 6 : 9,
                      ),
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ),
              ),
              if (box.maxWidth >= 300)
                IconButton(
                  tooltip: '发送图片',
                  onPressed: maySend ? () => _pick(true) : null,
                  padding: EdgeInsets.zero,
                  constraints: iconBounds,
                  icon: Icon(
                    Icons.image_outlined,
                    color: Color(0xffc8cad4),
                    size: compact ? 25 : 21,
                  ),
                ),
              if (!compact)
                IconButton(
                  tooltip: '发送文件',
                  onPressed: maySend ? () => _pick(false) : null,
                  padding: EdgeInsets.zero,
                  constraints: iconBounds,
                  icon: const Icon(
                    Icons.attach_file_rounded,
                    color: Color(0xffc8cad4),
                    size: 20,
                  ),
                ),
              IconButton(
                key: const Key('chat_send_button'),
                tooltip: '发送',
                padding: EdgeInsets.zero,
                constraints: iconBounds,
                onPressed: maySend ? () => _send() : null,
                icon: Icon(
                  Icons.send_rounded,
                  color: _highlight,
                  size: compact ? 24 : 20,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final messages = _messages.values.toList(growable: false);
    final reason = _sendError ?? _refreshError;
    return ColoredBox(
      color: conversationBase,
      child: LayoutBuilder(
        builder: (context, box) {
          final tiny = box.maxHeight < 115;
          final showTitle = box.maxHeight >= 260 && widget.title.isNotEmpty;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showTitle)
                Padding(
                  padding: const EdgeInsets.fromLTRB(15, 13, 12, 5),
                  child: Text(
                    widget.title,
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                    style: const TextStyle(
                      color: moonlight,
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                    ),
                  ),
                ),
              Expanded(child: _history(messages, box.maxWidth < 380)),
              // A soft keyboard can leave less space than a single input line.
              // Keep the draft and its focus when the available height changes.
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: showTitle ? box.maxHeight - 72 : box.maxHeight,
                ),
                child: SingleChildScrollView(
                  reverse: true,
                  primary: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_pending.isNotEmpty && !_denied && !_muted)
                        _attachments(),
                      if (_sending || _reading)
                        LinearProgressIndicator(
                          value: _progress,
                          minHeight: 2,
                          color: _highlight,
                          backgroundColor: workspaceLine,
                        ),
                      if (reason != null && (!tiny || _denied))
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 3,
                          ),
                          child: Text(
                            reason,
                            maxLines: box.maxHeight < 210 ? 1 : 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: dreamCoral,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      if (!_denied && !_muted)
                        _composer(box)
                      else if (!_denied)
                        const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          child: Text(
                            '已被文字禁言，仍可查看聊天记录。',
                            style: TextStyle(
                              color: workspaceSubtle,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      if (!_denied && box.maxHeight >= 112)
                        const Padding(
                          padding: EdgeInsets.fromLTRB(15, 1, 10, 7),
                          child: Text(
                            '长期保存 · 有频道权限的新老成员均可查看历史',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: workspaceSubtle,
                              fontSize: 11,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
