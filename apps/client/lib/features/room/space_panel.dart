import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'channel_chat.dart';
import 'latency.dart';

part 'space_forms.dart';
part 'space_people.dart';

const _caption = TextStyle(fontSize: 12, color: starlight);
const _accent = Color(0xff213c3c);

void _notify(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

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
    _notify(context, channel.isText ? '文字频道不能加入语音' : '你的身份不能进入这个频道。');
    return false;
  }
  if (channel.unlocked) return true;
  final result = await _unlockChannel(context, client, channel);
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
  String? _selected, _problem;
  bool _busy = false, _refreshing = false;
  int _revision = 0;
  SpaceClient get client => widget.client;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialChannel;
    unawaited(_refresh());
    _poll = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _searchField.dispose();
    _poll?.cancel();
    super.dispose();
  }

  void _apply(SpaceDetail data, {String? preferred}) {
    final current =
        _channel(data, preferred ?? _selected) ??
        data.channels
            .where((c) => c.isText && c.allowed && c.unlocked)
            .firstOrNull ??
        _channel(data, widget.current) ??
        data.channels.where((c) => c.allowed && c.unlocked).firstOrNull ??
        data.channels.firstOrNull;
    setState(() {
      _data = data;
      _selected = current?.id;
      if (current != null) widget.onChat?.call(current.id);
      _problem = null;
    });
  }

  Future<void> _refresh() async {
    if (_busy || _refreshing) return;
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
      setState(() {
        _problem = spaceError(e);
        if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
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
      if (mounted) _notify(context, spaceError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _select(VoiceChannel c) {
    _closeLeft();
    widget.onChat?.call(c.id);
    setState(() => _selected = c.id);
    if (c.allowed && !c.unlocked) {
      unawaited(_action(() => _unlockChannel(context, client, c)));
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
        _notify(context, '频道已经删除');
        return;
      }
      if (!await authorizeVoiceChannel(context, client, target)) return;
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      // Access checks and password entry can outlive a device takeover.
      if (previousCall != widget.call ||
          generation != widget.call?.callGeneration) {
        _notify(context, '通话已改变，请重新选择频道。');
        return;
      }
      if (widget.onJoin != null) {
        await widget.onJoin!(target.id);
      } else {
        Navigator.of(context).pop(target.id);
      }
    } catch (e) {
      if (mounted) _notify(context, spaceError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _edit({VoiceChannel? channel, String? kind}) {
    _frame.currentState?.closeDrawer();
    unawaited(
      _action(
        () => _editChannel(context, client, _data!, channel, kind),
        creating: channel == null,
      ),
    );
  }

  Future<void> _removeChannel(VoiceChannel channel) async {
    if (!await _confirm(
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
      _notify(context, '还有人在通话，请等所有人离开语音频道后再删除。');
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
      if (mounted) _notify(context, '已复制服务器加入 ID');
    } catch (_) {
      if (mounted) _notify(context, '没能复制加入 ID，请稍后重试。');
    }
  }

  Widget _joinId(String id) {
    return Tooltip(
      message: '复制服务器加入 ID',
      child: Material(
        color: _accent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: const Key('space_join_id'),
          onTap: () => _copyId(id),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '加入 ID',
                  style: TextStyle(fontSize: 12, color: dreamMint),
                ),
                const SizedBox(width: 9),
                Flexible(
                  child: Text(
                    id,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .3,
                      color: dreamMint,
                    ),
                  ),
                ),
                const SizedBox(width: 9),
                const Icon(Icons.copy_rounded, color: dreamMint, size: 15),
              ],
            ),
          ),
        ),
      ),
    );
  }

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
      case 'settings':
        if (data != null) {
          await _action(() => _editServer(context, client, data));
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

  Widget _channels(SpaceDetail data) {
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
            height: 35,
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
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(
                      Icons.add_rounded,
                      size: 18,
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
                child: Text('还没有频道', style: _caption),
              ),
            for (final c in channels) _channelRow(data, c),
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
            child: _joinId(data.inviteCode!),
          ),
        section(true),
        const SizedBox(height: 10),
        section(false),
        if (_query.isNotEmpty &&
            !data.channels.any((c) => c.name.toLowerCase().contains(_query)))
          const Padding(
            padding: EdgeInsets.all(14),
            child: Text('没有匹配的频道', style: _caption),
          ),
      ],
    );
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
      _searchField.requestFocus();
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
            child: data == null ? const SizedBox.shrink() : _channels(data),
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

  Widget _channelRow(SpaceDetail data, VoiceChannel c) {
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
              onSecondaryTap: canEdit && !_busy
                  ? () => _edit(channel: c)
                  : null,
              onLongPress: canEdit && !_busy ? () => _edit(channel: c) : null,
              child: SizedBox(
                height: 38,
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
                            fontSize: 14,
                          ),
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
              for (final member in peers) _voiceRow(room!, member)
            else
              for (final m in present)
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 5, 8, 5),
                  child: Row(
                    children: [
                      DreamAvatar(m.name, size: 21, photo: client.portrait(m)),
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
    bool small = false,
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
      onSecondaryTap: openVolume,
      child: Padding(
        padding: EdgeInsets.fromLTRB(small ? 4 : 22, 5, 6, 5),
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
              child: DreamAvatar(
                name,
                size: 23,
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
    final joinLabel = here
        ? '当前语音'
        : widget.current != null
        ? '切换语音'
        : '加入语音';
    final title = c?.name ?? '选择频道';
    final join = canOpen && !c.isText;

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
                  if (narrow && short)
                    IconButton(
                      tooltip: '频道列表',
                      onPressed: () => _frame.currentState?.openDrawer(),
                      icon: const Icon(Icons.menu_rounded),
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
                        if (!short && canOpen && (!c.isText || !c.canWrite))
                          Text(
                            !c.canWrite
                                ? '${c.isText ? '只读' : '仅收听'} · 当前身份不能发言'
                                : '${c.people} 人在语音',
                            style: _caption,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  if (join)
                    narrow || short
                        ? Tooltip(
                            message: joinLabel,
                            child: FilledButton.tonal(
                              key: const Key('space_voice_join'),
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(54, 36),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                ),
                                foregroundColor: dreamMint,
                                backgroundColor: _accent,
                              ),
                              onPressed: here || _busy ? null : () => _join(c),
                              child: Text(
                                here
                                    ? '通话中'
                                    : widget.current == null
                                    ? '加入'
                                    : '切换',
                              ),
                            ),
                          )
                        : FilledButton.tonalIcon(
                            key: const Key('space_voice_join'),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              minimumSize: const Size(64, 36),
                            ),
                            onPressed: here || _busy ? null : () => _join(c),
                            icon: const Icon(
                              Icons.headphones_rounded,
                              size: 17,
                            ),
                            label: Text(joinLabel),
                          ),
                  if (canEdit)
                    PopupMenuButton<String>(
                      tooltip: '调整频道',
                      icon: const Icon(Icons.tune_rounded, size: 21),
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
                      size: 21,
                      color: !rosterDrawer && !_hideRoster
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
          child: canOpen
              ? ChannelChat(
                  key: ValueKey((client.id, c.id)),
                  client: client,
                  channel: c.id,
                  self: data.self,
                  authors: {
                    for (final m in data.members)
                      if (!m.blocked) m.id: m,
                  },
                  channelName: c.name,
                  title: '',
                )
              : _gate(c),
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
              const Text('请联系房主分配身份。', style: _caption),
            if (c != null && eligible)
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _action(() => _unlockChannel(context, client, c)),
                child: const Text('输入密码'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _layout(BuildContext context, BoxConstraints box) {
    final data = _data;
    final narrow = box.maxWidth < 740;
    final hasRail = widget.rail != null;
    final drawerRoster = box.maxWidth < 980;
    final showRoster = !drawerRoster && !_hideRoster;
    final compact = narrow || box.maxHeight < 374;
    final short = box.maxHeight < 265;
    final tiny = box.maxHeight < 190;
    final left = (box.maxWidth * .207).clamp(219.0, 252.0);
    final right = (box.maxWidth * .202).clamp(219.0, 255.0);
    final roster = data == null
        ? null
        : _SpacePeople(
            data: data,
            client: client,
            busy: _busy,
            onAction: _action,
            call: widget.call,
          );
    final sidebar = _channelPane(data, narrow: narrow, compact: compact);
    final members = widget.call?.members ?? const <RoomMemberView>[];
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
                    if (narrow && !short && data != null) _mobileHeader(data),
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
                    if (narrow && !short && members.isNotEmpty)
                      Material(
                        color: channelBase,
                        child: SizedBox(
                          height: 39,
                          child: ListView.separated(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            scrollDirection: Axis.horizontal,
                            itemCount: members.length,
                            separatorBuilder: (_, _) => const VerticalDivider(
                              width: 13,
                              indent: 8,
                              endIndent: 8,
                              color: workspaceLine,
                            ),
                            itemBuilder: (context, i) => SizedBox(
                              width: 161,
                              child: _voiceRow(
                                widget.call!,
                                members[i],
                                small: true,
                              ),
                            ),
                          ),
                        ),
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
        if (compact && widget.dock != null && box.maxHeight >= 126)
          widget.dock!(true),
      ],
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _toggleSearch(narrow),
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
            ? Drawer(child: SafeArea(child: roster))
            : null,
        body: SafeArea(child: content),
      ),
    );
  }

  Widget _mobileHeader(SpaceDetail data) {
    return Material(
      color: channelBase,
      child: SizedBox(
        height: 42,
        child: Row(
          children: [
            IconButton(
              tooltip: '频道列表',
              onPressed: () => _frame.currentState?.openDrawer(),
              icon: const Icon(Icons.menu_rounded, size: 21),
            ),
            Expanded(
              child: InkWell(
                onTap: () => _frame.currentState?.openDrawer(),
                child: Text(
                  data.name.isEmpty ? client.name : data.name,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            if (data.inviteCode != null)
              Flexible(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: _joinId(data.inviteCode!),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _layout);
}
