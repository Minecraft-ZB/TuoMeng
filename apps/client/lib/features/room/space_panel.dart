import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/chat_cache.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import '../space_join_id.dart';
import 'channel_chat.dart';
import 'channel_mentions.dart';
import 'latency.dart';
import 'voice_avatar.dart';
import 'voice_dock.dart';

import 'space_forms.dart';
import 'space_people.dart';
import 'space_voice.dart';
import 'space_shared.dart';
import 'member_actions.dart';
export 'space_forms.dart' show confirmDeleteSpace;

VoiceChannel? _channel(SpaceDetail data, String? id) =>
    data.channels.where((item) => item.id == id).firstOrNull;

/// Both lobby shortcuts and the in-call strip must clear the access check
/// before leaving any active call. The server also checks the actual admission.
Future<bool> authorizeVoiceChannel(
  BuildContext context,
  SpaceClient client,
  VoiceChannel channel,
) async {
  if (!channel.allowed || channel.isText) {
    showSpaceNotice(context, channel.isText ? '文字频道不能加入语音' : '你的身份不能进入这个频道。');
    return false;
  }
  if (channel.unlocked) return true;
  final result = await unlockSpaceChannel(context, client, channel);
  final granted = result == null ? null : _channel(result, channel.id);
  return granted != null &&
      granted.allowed &&
      granted.unlocked &&
      !granted.isText;
}

/// Dashboard for a single team. A conversation is keyed to its channel, so
/// drafts, attachment previews and requests never carry across channels.
class SpacePanelView extends StatefulWidget {
  const SpacePanelView({
    super.key,
    required this.client,
    this.current,
    this.call,
    this.rail,
    this.dock,
    this.notices = const [],
    this.personal,
    this.onJoin,
    this.onHome,
    this.onDetail,
    this.onProfile,
    this.onChanged,
    this.onDeleted,
    this.onServerAction,
    this.lostVoice,
    this.initialChannel,
    this.onChat,
    this.voiceRequest = 0,
  });
  final Widget Function(bool small, VoidCallback? close)? rail;
  final Widget Function(bool compact)? dock;
  final List<Widget> notices;
  final Widget? personal;
  final Future<void> Function(String)? onJoin, onServerAction;
  final VoidCallback? onHome;
  final Future<void> Function(SpaceDetail)? onDetail;
  final Future<void> Function(SpaceDetail)? onProfile;
  final Future<void> Function()? onDeleted, onChanged, lostVoice;
  final String? initialChannel;
  final ValueChanged<String>? onChat;
  final int voiceRequest;
  final SpaceClient client;
  final String? current;
  final VoiceRoomController? call;

  @override
  State<SpacePanelView> createState() => _SpacePanelState();
}

class _SpacePanelState extends State<SpacePanelView> {
  final _frame = GlobalKey<ScaffoldState>();
  SpaceDetail? _data;
  Timer? _poll;
  SpaceEvents? _events;
  StreamSubscription<String>? _signals;
  int _failedPolls = 0;
  bool _refreshAgain = false;
  Timer? _unreadDelay;
  final _mentions = ChannelMentions();
  (String, int)? _mentionNotice;
  Timer? _mentionTimer;
  void _notifyMention(VoiceChannel channel) {
    // Always present the in-app banner. A system notification is an optional
    // extra, and a slow or denied OS request must never block this UI.
    _mentionNotice = (channel.id, channel.latestMentionId);
    _mentionTimer?.cancel();
    _mentionTimer = Timer(const Duration(seconds: 7), _dismissMention);
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null &&
        state != AppLifecycleState.resumed &&
        state != AppLifecycleState.detached) {
      unawaited(sendSystemMention());
    }
  }

  void _dismissMention() {
    _mentionTimer?.cancel();
    if (mounted) setState(() => _mentionNotice = null);
  }

  void _watch() {
    _signals?.cancel();
    _events?.dispose();
    _events = client.listen();
    _signals = _events!.changes.listen((signal) {
      if (!mounted) return;
      widget.call?.setSpaceUpdates(signal != 'offline');
      if (signal == 'ready' || signal == 'space') {
        unawaited(_refresh());
        if (widget.call != null) unawaited(widget.call!.refreshRoomState());
      }
      if (signal.startsWith('chat/')) {
        // Mentions include the selected channel, even while minimized.
        // Coalesce events without fetching any other channel's chat bodies.
        _unreadDelay ??= Timer(const Duration(milliseconds: 450), () {
          _unreadDelay = null;
          if (mounted) unawaited(_refresh());
        });
      }
      if (signal == 'offline' || signal == 'ready') _schedule();
    });
    unawaited(_events!.start());
  }

  void _schedule() {
    _poll?.cancel();
    if (!mounted) return;
    final delay = _failedPolls > 0
        ? 2 << _failedPolls.clamp(1, 5)
        : _events?.connected == true
        ? 60
        : 4;
    _poll = Timer(Duration(seconds: delay), () {
      if (_busy || _refreshing) {
        _schedule();
        return;
      }
      unawaited(_refresh());
    });
  }

  String? _selected, _problem;
  bool _busy = false, _refreshing = false;
  int _revision = 0;
  SpaceClient get client => widget.client;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_searchShortcut);
    _selected = widget.initialChannel;
    unawaited(_refresh());
    _schedule();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_searchShortcut);
    _searchField.dispose();
    _unreadDelay?.cancel();
    _mentionTimer?.cancel();
    if (_events != null) widget.call?.setSpaceUpdates(false);
    _poll?.cancel();
    _signals?.cancel();
    _events?.dispose();
    super.dispose();
  }

  void _apply(SpaceDetail data, {String? preferred}) {
    _failedPolls = 0;
    final previous = _data;
    if (previous != null && previous.self == data.self) {
      for (final old in previous.channels.where(
        (c) => c.isText && c.allowed && c.unlocked,
      )) {
        final next = _channel(data, old.id);
        if (next == null || !next.isText || !next.allowed || !next.unlocked) {
          unawaited(
            ChatCache.clear(
              ChatCache.owner(client.service, data.self),
              space: client.id,
              scope: client.imageScope(data.self, old.id),
            ),
          );
        }
      }
    }
    if (data.events && _events == null) _watch();
    final mentioned = _mentions.receive(client.id, data);
    final current =
        _channel(data, preferred ?? _selected) ??
        _channel(data, widget.current) ??
        data.channels
            .where((c) => c.isText && c.allowed && c.unlocked)
            .firstOrNull ??
        data.channels.where((c) => c.allowed && c.unlocked).firstOrNull ??
        data.channels.firstOrNull;
    setState(() {
      _data = data;
      if (mentioned != null) _notifyMention(mentioned);
      _selected = current?.id;
      if (current != null) widget.onChat?.call(current.id);
      _problem = null;
    });
  }

  Future<void> _refresh() async {
    if (_busy || _refreshing) {
      _refreshAgain = true;
      return;
    }
    _refreshing = true;
    final revision = _revision;
    final generation = widget.call?.callGeneration;
    try {
      final data = await client.detail();
      if (mounted && revision == _revision) {
        _apply(data);
        if (widget.onProfile != null) unawaited(widget.onProfile!(data));
        if (generation != null && generation == widget.call?.callGeneration) {
          await widget.onDetail?.call(data);
        }
      }
    } catch (e) {
      if (!mounted || revision != _revision) return;
      _failedPolls++;
      setState(() {
        _problem = spaceError(e);
        if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
          final user = _data?.self;
          if (user != null && (e.statusCode == 403 || e.statusCode == 404)) {
            unawaited(
              ChatCache.clear(
                ChatCache.owner(client.service, user),
                space: client.id,
              ),
            );
          }
          _mentions.clear();
          _mentionNotice = null;
          _data = null;
          _selected = null;
          _frame.currentState?.closeDrawer();
          _frame.currentState?.closeEndDrawer();
        }
      });
      if (e is ApiException &&
          [401, 403, 404].contains(e.statusCode) &&
          generation != null &&
          generation == widget.call?.callGeneration) {
        await widget.lostVoice?.call();
      }
    } finally {
      _refreshing = false;
      _schedule();
      if (_refreshAgain && mounted && !_busy) {
        _refreshAgain = false;
        scheduleMicrotask(() {
          if (mounted) unawaited(_refresh());
        });
      }
    }
  }

  Future<void> _action(
    Future<SpaceDetail?> Function() task, {
    bool creating = false,
  }) async {
    if (_busy || !mounted) return;
    _revision++;
    setState(() => _busy = true);
    try {
      final before = _data;
      final data = await task();
      if (!mounted || data == null) return;
      final newChannel = creating
          ? data.channels
                .where((c) => !before!.channels.any((old) => old.id == c.id))
                .firstOrNull
          : null;
      _apply(data, preferred: newChannel?.id);
    } catch (e) {
      if (mounted) showSpaceNotice(context, spaceError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _select(VoiceChannel c) {
    _closeLeft();
    widget.onChat?.call(c.id);
    setState(() => _selected = c.id);
    if (c.allowed && !c.unlocked) {
      unawaited(_action(() => unlockSpaceChannel(context, client, c)));
    }
  }

  Future<void> _join(VoiceChannel channel) async {
    if (_busy || channel.isText || channel.id == widget.current) return;
    final previousCall = widget.call;
    final generation = previousCall?.callGeneration;
    _revision++;
    setState(() => _busy = true);
    try {
      final data = await client.detail();
      if (!mounted) return;
      _apply(data);
      final target = _channel(data, channel.id);
      if (target == null) {
        showSpaceNotice(context, '频道已经删除');
        return;
      }
      if (!await authorizeVoiceChannel(context, client, target)) return;
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      // Access checks and password entry can outlive a device takeover.
      if (previousCall != widget.call ||
          generation != widget.call?.callGeneration) {
        showSpaceNotice(context, '通话已改变，请重新选择频道。');
        return;
      }
      if (widget.onJoin != null) {
        await widget.onJoin!(target.id);
      } else {
        Navigator.of(context).pop(target.id);
      }
    } catch (e) {
      if (mounted) showSpaceNotice(context, spaceError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _edit({VoiceChannel? channel, String? kind}) {
    _frame.currentState?.closeDrawer();
    unawaited(
      _action(
        () => editSpaceChannel(context, client, _data!, channel, kind),
        creating: channel == null,
      ),
    );
  }

  Future<void> _removeChannel(VoiceChannel channel) async {
    if (!await confirmSpaceAction(
      context,
      '删除「${channel.name}」？',
      '频道中的消息和附件会被永久删除。有人通话时不能删除。有历史消息时仅房主能删除。',
      '删除频道',
      danger: true,
    )) {
      return;
    }
    await _action(
      () =>
          client.channel('delete', channelId: channel.id, confirmHistory: true),
    );
  }

  Future<void> _deleteSpace(SpaceDetail data) async {
    if (!data.owner || _busy) return;
    if (data.channels.any((c) => c.people > 0) || widget.current != null) {
      showSpaceNotice(context, '还有人在通话，请等所有人离开语音频道后再删除。');
      return;
    }
    _revision++;
    setState(() => _busy = true);
    try {
      final deleted = await confirmDeleteSpace(context, client);
      if (mounted && deleted) {
        if (widget.onDeleted != null) {
          await widget.onDeleted!();
        } else {
          Navigator.of(context).pop();
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyId(String id) async {
    try {
      await Clipboard.setData(ClipboardData(text: id));
      if (mounted) showSpaceNotice(context, '已复制服务器加入 ID');
    } catch (_) {
      if (mounted) showSpaceNotice(context, '没能复制加入 ID，请稍后重试。');
    }
  }

  Widget _joinId(String id, {bool mobile = false}) => SpaceJoinIdChip(
    id,
    actionKey: const Key('space_join_id'),
    onCopy: () => _copyId(id),
    large: mobile,
  );

  Widget _callControls(VoiceRoomController room) => AnimatedBuilder(
    animation: room,
    builder: (context, _) {
      if (!room.isInRoom) return const SizedBox.shrink();
      final deaf = room.isDeafened;
      final blocked = room.isHostMuted;
      final muted = room.isManualMuted;
      final active = room.isMicActivelyPublishing;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: const Key('space_call_mute'),
            tooltip: blocked
                ? '房主禁麦中'
                : deaf
                ? '已闭耳，先恢复收听'
                : muted
                ? '取消静音'
                : '静音',
            onPressed: blocked || deaf ? null : room.toggleMute,
            icon: Icon(
              active ? Icons.mic_rounded : Icons.mic_off_rounded,
              size: 20,
              color: blocked || muted || deaf
                  ? dreamCoral
                  : active
                  ? dreamMint
                  : starlight,
            ),
          ),
          IconButton(
            key: const Key('space_call_deafen'),
            tooltip: deaf ? '恢复收听' : '闭耳',
            onPressed: room.toggleDeafen,
            icon: Icon(
              deaf ? Icons.headset_off_rounded : Icons.headset_rounded,
              size: 20,
              color: deaf ? dreamCoral : dreamMint,
            ),
          ),
        ],
      );
    },
  );

  bool _hideRoster = false, _hideText = false, _hideVoice = false;
  String _query = '';
  bool _search = false;
  final _searchField = FocusNode();

  @override
  void didUpdateWidget(SpacePanelView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.client, oldWidget.client) && _events != null) {
      _watch();
    }
    if (widget.call != oldWidget.call && _events != null) {
      oldWidget.call?.setSpaceUpdates(false);
      widget.call?.setSpaceUpdates(_events!.connected);
    }
    if (widget.voiceRequest != oldWidget.voiceRequest &&
        widget.current != null) {
      _selected = widget.current;
      _hideVoice = false;
      _query = '';
      _search = false;
    }
    if (widget.current != oldWidget.current || widget.call != oldWidget.call) {
      _revision++;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_refresh());
      });
    }
  }

  void _closeLeft() {
    if (_frame.currentState?.isDrawerOpen == true) {
      _frame.currentState?.closeDrawer();
    }
  }

  Future<void> _serverAction(String option, SpaceDetail? data) async {
    _closeLeft();
    switch (option) {
      case 'home':
        widget.onHome?.call();
      case 'refresh':
        await _refresh();
        await widget.onChanged?.call();
      case 'id':
        if (data?.inviteCode != null) await _copyId(data!.inviteCode!);
      case 'audit':
        if (data?.manages != true) return;
        try {
          final events = await client.audit();
          if (!mounted || _data?.manages != true) return;
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('管理记录'),
              content: SizedBox(
                width: 460,
                height: 320,
                child: events.isEmpty
                    ? const Center(child: Text('暂无管理记录'))
                    : ListView.separated(
                        itemCount: events.length,
                        separatorBuilder: (_, _) => const Divider(),
                        itemBuilder: (_, i) => SelectableText(
                          events[i],
                          style: const TextStyle(fontSize: 14, height: 1.6),
                        ),
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭'),
                ),
              ],
            ),
          );
        } on Exception catch (e) {
          if (mounted) showSpaceNotice(context, spaceError(e));
        }
      case 'settings':
        if (data != null) {
          await _action(() => editSpaceServer(context, client, data));
          await widget.onChanged?.call();
        }
      case 'delete':
        if (data != null) await _deleteSpace(data);
      default:
        await widget.onServerAction?.call(option);
        if (mounted) await _refresh();
    }
  }

  Widget _serverName(SpaceDetail? data) {
    final name = data?.name.isNotEmpty == true ? data!.name : client.name;
    return SizedBox(
      height: 53,
      child: Material(
        color: channelBase,
        child: Row(
          children: [
            if (widget.rail == null)
              IconButton(
                tooltip: widget.call == null ? '返回' : '返回通话',
                onPressed: () => Navigator.maybePop(context),
                icon: const Icon(Icons.arrow_back_rounded, size: 19),
              ),
            Expanded(
              child: PopupMenuButton<String>(
                tooltip: '服务器菜单',
                position: PopupMenuPosition.under,
                enabled: !_busy,
                onSelected: (v) => _serverAction(v, data),
                itemBuilder: (_) => [
                  if (widget.onHome != null)
                    const PopupMenuItem(value: 'home', child: Text('我的服务器')),
                  if (data?.inviteCode != null) ...[
                    const PopupMenuItem(value: 'id', child: Text('复制加入 ID')),
                    if (widget.onServerAction != null)
                      const PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
                  ],
                  const PopupMenuItem(value: 'refresh', child: Text('刷新服务器')),
                  if (data?.manages == true)
                    const PopupMenuItem(value: 'audit', child: Text('管理记录')),
                  if (data?.owner == true) ...[
                    if (widget.onServerAction != null)
                      const PopupMenuItem(
                        value: 'appearance',
                        child: Text('服务器名称与头像'),
                      ),
                    const PopupMenuItem(
                      value: 'settings',
                      child: Text('服务器设置与身份'),
                    ),
                    if (widget.onServerAction != null)
                      const PopupMenuItem(
                        value: 'rotate',
                        child: Text('更换邀请码'),
                      ),
                    const PopupMenuDivider(),
                    const PopupMenuItem(
                      value: 'delete',
                      child: Text('删除服务器', style: TextStyle(color: dreamCoral)),
                    ),
                  ] else if (data != null && widget.onServerAction != null)
                    const PopupMenuItem(
                      value: 'leave',
                      child: Text('退出服务器', style: TextStyle(color: dreamCoral)),
                    ),
                ],
                child: Padding(
                  padding: const EdgeInsets.only(left: 13, right: 3),
                  child: Row(
                    children: [
                      if (data?.locked == true)
                        const Padding(
                          padding: EdgeInsets.only(right: 5),
                          child: Icon(
                            Icons.lock_rounded,
                            size: 14,
                            color: workspaceSubtle,
                          ),
                        ),
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: moonlight,
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                      ),
                      const SizedBox(width: 5),
                      const Icon(
                        Icons.expand_more_rounded,
                        color: workspaceSubtle,
                        size: 19,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (data?.inviteCode != null && widget.onServerAction != null)
              IconButton(
                tooltip: '邀请好友',
                onPressed: () => _serverAction('link', data),
                icon: const Icon(
                  Icons.person_add_alt_1_rounded,
                  size: 18,
                  color: workspaceSubtle,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _channels(SpaceDetail data, {required bool narrow}) {
    Widget section(bool text) {
      final channels = data.channels.where(
        (item) =>
            item.isText == text && item.name.toLowerCase().contains(_query),
      );
      final label = text ? '文字频道' : '语音频道';
      final folded = _query.isEmpty && (text ? _hideText : _hideVoice);
      if (_query.isNotEmpty && channels.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: narrow ? 48 : 35,
            child: Row(
              children: [
                Expanded(
                  child: InkWell(
                    onTap: () => setState(() {
                      if (text) {
                        _hideText = !_hideText;
                      } else {
                        _hideVoice = !_hideVoice;
                      }
                    }),
                    child: Row(
                      children: [
                        Icon(
                          folded
                              ? Icons.chevron_right_rounded
                              : Icons.expand_more_rounded,
                          color: workspaceSubtle,
                          size: 17,
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: workspaceSubtle,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${channels.length}',
                          style: const TextStyle(
                            color: Color(0xff8f929c),
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (data.manages)
                  IconButton(
                    tooltip: '新建$label',
                    onPressed: _busy
                        ? null
                        : () => _edit(kind: text ? 'text' : 'voice'),
                    visualDensity: narrow
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    icon: Icon(
                      Icons.add_rounded,
                      size: narrow ? 23 : 18,
                      color: workspaceSubtle,
                    ),
                  ),
              ],
            ),
          ),
          if (!folded) ...[
            if (channels.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(22, 6, 0, 6),
                child: Text('还没有频道', style: spaceCaption),
              ),
            for (final c in channels) _channelRow(data, c, narrow: narrow),
          ],
        ],
      );
    }

    return ListView(
      key: PageStorageKey('space_channels_${client.id}'),
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        if (data.inviteCode != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(3, 2, 3, 6),
            child: _joinId(data.inviteCode!, mobile: narrow),
          ),
        section(true),
        const SizedBox(height: 10),
        section(false),
        if (_query.isNotEmpty &&
            !data.channels.any((c) => c.name.toLowerCase().contains(_query)))
          const Padding(
            padding: EdgeInsets.all(14),
            child: Text('没有匹配的频道', style: spaceCaption),
          ),
      ],
    );
  }

  bool _narrow = false;
  bool _searchShortcut(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final open =
        event.logicalKey == LogicalKeyboardKey.keyK &&
        keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed;
    if (!open && !(event.logicalKey == LogicalKeyboardKey.escape && _search)) {
      return false;
    }
    if (!open || !_search) {
      _toggleSearch(_narrow);
    } else {
      _searchField.requestFocus();
    }
    return true;
  }

  void _toggleSearch(bool narrow) {
    setState(() {
      _search = !_search;
      _query = '';
      if (_search) {
        _hideText = _hideVoice = false;
      }
    });
    if (_search) {
      if (narrow) _frame.currentState?.openDrawer();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _search) _searchField.requestFocus();
      });
    } else {
      _searchField.unfocus();
      if (narrow) _closeLeft();
    }
  }

  Widget _channelPane(
    SpaceDetail? data, {
    required bool narrow,
    required bool compact,
  }) {
    return Material(
      color: channelBase,
      child: Column(
        children: [
          _serverName(data),
          const Divider(height: 1, color: workspaceLine),
          if (_search)
            Padding(
              padding: const EdgeInsets.all(9),
              child: SizedBox(
                height: 36,
                child: TextField(
                  focusNode: _searchField,
                  onSubmitted: (v) {
                    if (_busy || data == null) return;
                    final matches = data.channels.where(
                      (c) =>
                          c.name.toLowerCase().contains(v.trim().toLowerCase()),
                    );
                    final target =
                        matches.where((c) => c.isText).firstOrNull ??
                        matches.firstOrNull;
                    if (target == null) return;
                    _toggleSearch(narrow);
                    _select(target);
                  },
                  key: const Key('channel_filter'),
                  onChanged: (v) =>
                      setState(() => _query = v.trim().toLowerCase()),
                  style: const TextStyle(fontSize: 13),
                  decoration: InputDecoration(
                    hintText: '查找频道',
                    isDense: true,
                    contentPadding: const EdgeInsets.fromLTRB(12, 9, 4, 8),
                    fillColor: railBase,
                    suffixIcon: IconButton(
                      tooltip: '关闭查找',
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () => _toggleSearch(narrow),
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: data == null
                ? const SizedBox.shrink()
                : _channels(data, narrow: narrow),
          ),
          if (widget.dock != null && !compact)
            widget.dock!(false)
          else if (widget.personal != null)
            widget.personal!
          else if (!narrow && widget.rail == null && widget.call != null)
            _callControls(widget.call!),
        ],
      ),
    );
  }

  Future<void> _channelActions(
    Offset global,
    VoiceChannel channel,
    bool canEdit,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(global);
    final result = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        point & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        PopupMenuItem(
          value: 'show',
          child: Text(channel.isText ? '查看文字频道' : '查看语音频道'),
        ),
        if (!channel.isText &&
            channel.id != widget.current &&
            widget.onJoin != null)
          PopupMenuItem(
            value: 'join',
            enabled: channel.allowed,
            child: const Text('加入语音'),
          ),
        if (canEdit) ...[
          const PopupMenuDivider(),
          const PopupMenuItem(value: 'edit', child: Text('名称、密码与权限')),
          if (!channel.isDefault)
            const PopupMenuItem(
              value: 'delete',
              child: Text('删除频道', style: TextStyle(color: dreamCoral)),
            ),
        ],
      ],
    );
    if (!mounted || _busy || result == null) return;
    switch (result) {
      case 'show':
        _select(channel);
      case 'join':
        await _join(channel);
      case 'edit':
        _edit(channel: channel);
      case 'delete':
        await _removeChannel(channel);
    }
  }

  Widget _channelRow(SpaceDetail data, VoiceChannel c, {required bool narrow}) {
    final current = widget.current == c.id;
    final selected = _selected == c.id;
    final usable = c.allowed && c.unlocked;
    final room = current ? widget.call : null;
    final peers = room?.members ?? const <RoomMemberView>[];
    final present = data.members.where((m) => m.channel == c.id && !m.blocked);
    final count = current && peers.isNotEmpty ? peers.length : c.people;
    final icon = c.isText
        ? Icons.tag_rounded
        : current
        ? Icons.graphic_eq_rounded
        : Icons.volume_up_rounded;
    final color = selected
        ? moonlight
        : current
        ? voiceGreen
        : usable
        ? const Color(0xffbec0cb)
        : const Color(0xff999ca8);
    final canEdit = data.owner || (data.manages && usable && c.canWrite);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Column(
        children: [
          Material(
            color: selected ? const Color(0xff393b47) : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            child: InkWell(
              key: ValueKey('space_channel_${c.id}'),
              borderRadius: BorderRadius.circular(7),
              hoverColor: const Color(0xff2e303a),
              onTap: _busy ? null : () => _select(c),
              onDoubleTap: (_busy || c.isText || widget.onJoin == null)
                  ? null
                  : () {
                      _closeLeft();
                      setState(() => _selected = c.id);
                      widget.onChat?.call(c.id);
                      if (!current) unawaited(_join(c));
                    },
              onSecondaryTapDown: _busy
                  ? null
                  : (details) =>
                        _channelActions(details.globalPosition, c, canEdit),
              onLongPress: canEdit && !_busy ? () => _edit(channel: c) : null,
              child: SizedBox(
                height: narrow ? 50 : 38,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  child: Row(
                    children: [
                      Icon(icon, size: 20, color: current ? voiceGreen : color),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          c.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: color,
                            fontSize: narrow ? 16 : 14,
                          ),
                        ),
                      ),
                      if (usable &&
                          !selected &&
                          c.isText &&
                          (c.unread ?? 0) > 0)
                        Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: Badge.count(
                            key: ValueKey('unread_${c.id}'),
                            count: c.unread!,
                            maxCount: 99,
                            backgroundColor: voiceGreen,
                            textColor: const Color(0xff122027),
                          ),
                        ),
                      if (!usable || c.locked || c.access != 'member')
                        Padding(
                          padding: const EdgeInsets.only(left: 5),
                          child: Tooltip(
                            message: !c.allowed
                                ? '身份受限'
                                : !c.unlocked
                                ? '需要频道密码'
                                : c.locked
                                ? '已解锁'
                                : '限制身份',
                            child: Icon(
                              !usable
                                  ? Icons.lock_outline_rounded
                                  : c.locked
                                  ? Icons.lock_open_rounded
                                  : Icons.shield_outlined,
                              color: workspaceSubtle,
                              size: 14,
                            ),
                          ),
                        ),
                      if (!c.isText && count > 0)
                        Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: Text(
                            '$count',
                            style: const TextStyle(
                              color: voiceGreen,
                              fontSize: 12,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (!c.isText && usable) ...[
            if (peers.isNotEmpty)
              for (final member in peers)
                _voiceRow(room!, member, narrow: narrow)
            else
              for (final m in present)
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 5, 8, 5),
                  child: Row(
                    children: [
                      VoiceAvatar(
                        m.name,
                        size: narrow ? 30 : 23,
                        device: m.deviceKind,
                        photo: client.portrait(m),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          m.name,
                          style: const TextStyle(
                            color: workspaceSubtle,
                            fontSize: 13,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (m.voiceMuted)
                        const Icon(
                          Icons.mic_off_rounded,
                          size: 14,
                          color: dreamCoral,
                        ),
                    ],
                  ),
                ),
          ],
        ],
      ),
    );
  }

  Widget _voiceRow(
    VoiceRoomController room,
    RoomMemberView m, {
    required bool narrow,
  }) {
    final speaking = m.isSpeaking;
    final profile = _data?.members
        .where(
          (p) => m.isLocal
              ? p.id == _data?.self
              : p.participant == m.participantId,
        )
        .firstOrNull;
    final name = profile?.name ?? m.nickname;
    void openVolume() => unawaited(
      showVoiceVolume(
        context,
        room,
        m,
        name: name,
        photo: client.portrait(profile),
      ),
    );
    return InkWell(
      key: ValueKey('voice_peer_${m.participantId}'),
      borderRadius: BorderRadius.circular(7),
      onTap: openVolume,
      onSecondaryTapUp: (details) {
        final data = _data;
        if (profile == null || m.isLocal || data == null) return openVolume();
        if (!_busy) {
          unawaited(
            SpaceMemberActions(
              context,
              client,
              data,
              room,
              _action,
            ).openMenu(profile, details.globalPosition, true),
          );
        }
      },
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          narrow ? 10 : 22,
          narrow ? 9 : 5,
          6,
          narrow ? 9 : 5,
        ),
        child: Row(
          children: [
            Tooltip(
              message: speaking
                  ? '正在说话'
                  : m.isMuted
                  ? '已闭麦'
                  : m.isLocal
                  ? '我的麦克风'
                  : '调整收听音量',
              child: VoiceAvatar(
                name,
                device: m.deviceKind ?? profile?.deviceKind,
                size: narrow ? 30 : 23,
                speaking: speaking,
                photo: client.portrait(profile),
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: speaking ? voiceGreen : const Color(0xffd4d5de),
                  fontSize: 13,
                  fontWeight: speaking ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
            if (m.isDeafened || m.isMuted || m.isHostMuted)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(
                  m.isDeafened
                      ? Icons.headset_off_rounded
                      : Icons.mic_off_rounded,
                  size: 14,
                  color: m.isHostMuted ? dreamCoral : workspaceSubtle,
                ),
              ),
            VoicePing(rttMs: m.rttMs),
          ],
        ),
      ),
    );
  }

  Widget _conversation(
    SpaceDetail data, {
    required bool narrow,
    required bool rosterDrawer,
    required bool short,
    required bool tiny,
  }) {
    final c = _channel(data, _selected);
    final canOpen = c != null && c.allowed && c.unlocked;
    final canEdit =
        c != null && (data.owner || (data.manages && canOpen && c.canWrite));
    final here = c != null && c.id == widget.current;
    final title = c?.name ?? '选择频道';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!tiny)
          Material(
            color: conversationBase,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: narrow ? 2 : 12,
                vertical: short ? 0 : 3,
              ),
              child: Row(
                children: [
                  if (narrow)
                    IconButton(
                      tooltip: '频道列表',
                      onPressed: () => _frame.currentState?.openDrawer(),
                      icon: Badge(
                        key: const Key('channel_drawer_badge'),
                        backgroundColor: dreamMint,
                        isLabelVisible: data.channels.any(
                          (channel) =>
                              channel.isText &&
                              channel.id != _selected &&
                              channel.allowed &&
                              channel.unlocked &&
                              (channel.unread ?? 0) > 0,
                        ),
                        child: const Icon(Icons.menu_rounded),
                      ),
                    ),
                  if (c != null && (!narrow || !short)) ...[
                    Icon(
                      c.isText ? Icons.tag_rounded : Icons.volume_up_rounded,
                      size: 21,
                      color: workspaceSubtle,
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (narrow && !short && (!canOpen || c.canWrite))
                          Text(
                            data.name.isEmpty ? client.name : data.name,
                            style: spaceCaption,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        if (!short && canOpen && !c.canWrite)
                          Text(
                            c.isText ? '只读 · 当前身份不能发言' : '仅收听 · 当前身份不能发言',
                            style: spaceCaption,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  if (narrow && !short && data.inviteCode != null)
                    IconButton(
                      tooltip: '复制加入 ID',
                      onPressed: () => _copyId(data.inviteCode!),
                      icon: const Icon(
                        Icons.person_add_alt_1_rounded,
                        size: 22,
                      ),
                    ),
                  if (canEdit)
                    PopupMenuButton<String>(
                      tooltip: '调整频道',
                      icon: Icon(Icons.tune_rounded, size: narrow ? 24 : 21),
                      enabled: !_busy,
                      onSelected: (option) => option == 'edit'
                          ? _edit(channel: c)
                          : _removeChannel(c),
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'edit',
                          child: Text('名称、密码与权限'),
                        ),
                        if (!c.isDefault)
                          const PopupMenuItem(
                            value: 'delete',
                            child: Text(
                              '删除频道',
                              style: TextStyle(color: dreamCoral),
                            ),
                          ),
                      ],
                    ),
                  if (!narrow)
                    IconButton(
                      tooltip: '查找频道 · Ctrl+K',
                      icon: const Icon(Icons.search_rounded, size: 21),
                      onPressed: () => _toggleSearch(narrow),
                    ),
                  IconButton(
                    tooltip: '成员与权限',
                    onPressed: rosterDrawer
                        ? () => _frame.currentState?.openEndDrawer()
                        : () => setState(() => _hideRoster = !_hideRoster),
                    icon: Icon(
                      !rosterDrawer && !_hideRoster
                          ? Icons.people_alt_rounded
                          : Icons.people_alt_outlined,
                      size: narrow ? 26 : 21,
                      color: narrow || (!rosterDrawer && !_hideRoster)
                          ? moonlight
                          : workspaceSubtle,
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (!tiny) const Divider(height: 1, color: workspaceLine),
        Expanded(
          child: !canOpen
              ? _gate(c)
              : !c.isText
              ? VoiceStage(
                  key: ValueKey((client.id, c.id)),
                  actions: _busy
                      ? null
                      : SpaceMemberActions(
                          context,
                          client,
                          data,
                          widget.call,
                          _action,
                        ),
                  client: client,
                  data: data,
                  channel: c,
                  room: here ? widget.call : null,
                  current: here,
                  switching: widget.current != null,
                  join: _busy ? null : () => _join(c),
                )
              : ChannelChat(
                  key: ValueKey((client.id, c.id)),
                  draftScope: client.imageScope(data.self, c.id),
                  events: _events,
                  initialUnread: c.unread ?? 0,
                  markRead: c.unread == null
                      ? null
                      : (cursor) async {
                          await client.markRead(c.id, cursor);
                          if (mounted && (c.unread ?? 0) > 0) {
                            unawaited(_refresh());
                          }
                        },
                  client: client,
                  channel: c.id,
                  self: data.self,
                  authors: {
                    for (final m in data.members)
                      if (!m.blocked) m.id: m,
                  },
                  channelName: c.name,
                  title: '',
                ),
        ),
      ],
    );
  }

  Widget _gate(VoiceChannel? c) {
    final eligible = c?.allowed == true;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              eligible ? Icons.lock_outline_rounded : Icons.shield_outlined,
              color: dreamLilac,
              size: 34,
            ),
            const SizedBox(height: 12),
            Text(
              c == null
                  ? '请先选择频道'
                  : eligible
                  ? '这个频道设置了密码'
                  : '你的身份不能进入这个频道',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            if (c != null && !eligible)
              const Text('请联系房主分配身份。', style: spaceCaption),
            if (c != null && eligible)
              FilledButton(
                onPressed: _busy
                    ? null
                    : () =>
                          _action(() => unlockSpaceChannel(context, client, c)),
                child: const Text('输入密码'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _layout(BuildContext context, BoxConstraints box) {
    final data = _data;
    final landscapePhone =
        box.maxHeight < 420 && box.maxWidth >= 540 && box.maxWidth < 960;
    final narrow = box.maxWidth < 740 || landscapePhone;
    _narrow = narrow;
    final hasRail = widget.rail != null;
    final drawerRoster = box.maxWidth < 980;
    final showRoster = !drawerRoster && !_hideRoster;
    final compact = narrow || box.maxHeight < 374;
    final short = box.maxHeight < 265 || landscapePhone;
    final textOpen = data != null && _channel(data, _selected)?.isText == true;
    final tiny = box.maxHeight < (textOpen ? 245 : 190);
    final left = (box.maxWidth * .207).clamp(240.0, 276.0);
    final right = (box.maxWidth * .202).clamp(219.0, 255.0);
    final roster = data == null
        ? null
        : SpacePeople(
            data: data,
            client: client,
            busy: _busy,
            onAction: _action,
            call: widget.call,
          );
    final active = data == null ? null : _channel(data, widget.current);
    final sidebar = _channelPane(data, narrow: narrow, compact: compact);
    final mention = data?.channels
        .where(
          (c) =>
              c.isText &&
              c.allowed &&
              c.unlocked &&
              _mentionNotice == (c.id, c.latestMentionId),
        )
        .firstOrNull;
    final content = Column(
      children: [
        if (_problem != null && !tiny)
          Material(
            color: const Color(0xff482936),
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _problem!,
                    style: const TextStyle(color: dreamCoral, fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(onPressed: _refresh, child: const Text('重试')),
              ],
            ),
          ),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!narrow) ...[
                if (hasRail) widget.rail!(false, null),
                SizedBox(width: left, child: sidebar),
                const VerticalDivider(width: 1, color: workspaceLine),
              ],
              Expanded(
                child: Column(
                  children: [
                    if (widget.notices.isNotEmpty &&
                        !short &&
                        box.maxHeight > 350)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: box.maxHeight * .23,
                        ),
                        child: SingleChildScrollView(
                          primary: false,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                            child: Column(children: widget.notices),
                          ),
                        ),
                      ),
                    if (narrow &&
                        !short &&
                        widget.dock == null &&
                        widget.call != null)
                      Row(
                        children: [
                          IconButton(
                            tooltip: '返回通话',
                            onPressed: () => Navigator.maybePop(context),
                            icon: const Icon(Icons.arrow_back_rounded),
                          ),
                          const Spacer(),
                          _callControls(widget.call!),
                        ],
                      ),
                    Expanded(
                      child: data == null
                          ? Center(
                              child: _problem == null
                                  ? const CircularProgressIndicator()
                                  : TextButton(
                                      onPressed:
                                          widget.onHome ??
                                          () => Navigator.maybePop(context),
                                      child: const Text('我的服务器'),
                                    ),
                            )
                          : _conversation(
                              data,
                              narrow: narrow,
                              rosterDrawer: drawerRoster,
                              short: short,
                              tiny: tiny,
                            ),
                    ),
                  ],
                ),
              ),
              if (showRoster && roster != null) ...[
                const VerticalDivider(width: 1, color: workspaceLine),
                SizedBox(width: right, child: roster),
              ],
            ],
          ),
        ),
        if (compact &&
            widget.dock != null &&
            box.maxHeight >= 126 &&
            !(tiny && textOpen))
          CompactChatVoiceBar(active: textOpen, child: widget.dock!(true)),
      ],
    );
    return CallbackShortcuts(
      bindings: {
        for (final (key, step) in [
          (LogicalKeyboardKey.arrowDown, 1),
          (LogicalKeyboardKey.arrowUp, -1),
        ])
          SingleActivator(key, alt: true): () {
            if (_busy || data == null) return;
            final options = data.channels.where((c) => c.allowed).toList();
            if (options.isEmpty) return;
            final index = options.indexWhere((c) => c.id == _selected);
            _select(options[(index + step) % options.length]);
          },
      },
      child: Scaffold(
        key: _frame,
        backgroundColor: conversationBase,
        resizeToAvoidBottomInset: false,
        drawer: narrow
            ? Drawer(
                width: (box.maxWidth - 26).clamp(250.0, 331.0),
                child: SafeArea(
                  child: Row(
                    children: [
                      if (hasRail) widget.rail!(true, _closeLeft),
                      Expanded(child: sidebar),
                    ],
                  ),
                ),
              )
            : null,
        endDrawer: drawerRoster && roster != null
            ? Drawer(
                child: SafeArea(
                  child: Column(
                    children: [
                      Expanded(child: roster),
                      if (active != null &&
                          box.maxHeight >= 265 &&
                          !active.isText)
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: FilledButton.tonalIcon(
                            key: const Key('space_roster_return'),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(50),
                              foregroundColor: dreamMint,
                              backgroundColor: spaceAccent,
                            ),
                            onPressed: () {
                              _frame.currentState?.closeEndDrawer();
                              _select(active);
                            },
                            icon: const Icon(Icons.headphones_rounded),
                            label: Text(
                              '回到语音「${active.name}」',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              )
            : null,
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              content,
              if (mention != null)
                Positioned(
                  top: 8,
                  left: 8,
                  right: 8,
                  child: Center(
                    child: MentionNotice(
                      channel: mention.name,
                      onClose: _dismissMention,
                      onOpen: () {
                        _dismissMention();
                        if (!_busy) _select(mention);
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _layout);
}
