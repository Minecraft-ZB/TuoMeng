import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/lobby_controller.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'channel_chat.dart';

part 'space_forms.dart';
part 'space_people.dart';

const _caption = TextStyle(fontSize: 12, color: starlight);
const _sidebar = Color(0xff101a2c);
const _accent = Color(0xff163638);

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

/// This route never starts the microphone. Returning a channel ID is an
/// explicit join, distinct from opening its chat or inspecting the roster.
Future<void> showSpacePanel(
  BuildContext context,
  LobbyController lobby,
  Space space,
) async {
  final live = lobby.room.isSpaceCall && lobby.activeSpace?.id == space.id;
  final generation = lobby.room.callGeneration;
  final navigator = Navigator.of(context);
  final route = MaterialPageRoute<String>(
    builder: (_) => SpacePanelView(
      client: lobby.access(space),
      current: live ? lobby.activeChannel : null,
      call: live ? lobby.room : null,
    ),
  );
  // Rejoining from a second device can end this call while the dashboard
  // or one of its editors is open. Let the underlying lobby show why.
  void onRoomChanged() {
    if (lobby.room.isInRoom && generation == lobby.room.callGeneration) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!navigator.mounted || !route.isActive) return;
      navigator.popUntil(
        (item) => item == route || item.isFirst || item is! PopupRoute,
      );
      if (route.isActive) navigator.removeRoute(route);
    });
  }

  if (live) lobby.room.addListener(onRoomChanged);
  String? choice;
  try {
    choice = await navigator.push(route);
  } finally {
    if (live) lobby.room.removeListener(onRoomChanged);
  }
  if (generation != lobby.room.callGeneration || !lobby.signedIn) return;
  if (choice == null) {
    if (!live) await lobby.refresh();
  } else if (live) {
    await lobby.switchChannel(choice);
  } else {
    await lobby.voice(space, channel: choice);
  }
}

class SpaceStrip extends StatefulWidget {
  const SpaceStrip({
    super.key,
    required this.lobby,
    required this.client,
    required this.compact,
  });
  final LobbyController lobby;
  final SpaceClient client;
  final bool compact;
  @override
  State<SpaceStrip> createState() => _SpaceStripState();
}

class _SpaceStripState extends State<SpaceStrip> {
  SpaceDetail? _detail;
  Timer? _timer;
  bool _loading = false, _switching = false;
  String? _problem;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading || _switching) return;
    _loading = true;
    final lobby = widget.lobby;
    final room = lobby.room;
    final generation = room.callGeneration;
    try {
      final next = await widget.client.detail();
      if (!mounted || generation != room.callGeneration || _switching) return;
      final me = next.me;
      setState(() {
        _detail = next;
        _problem = null;
      });
      if (me != null &&
          me.participant == room.session?.participantId &&
          me.pending != null &&
          !room.isBusy &&
          !lobby.busy &&
          room.connectionPhase == RoomConnectionPhase.connected) {
        final target = _channel(next, me.pending);
        // Never interrupt a call or repeatedly prompt on a pending move.
        if (target != null &&
            !target.isText &&
            target.allowed &&
            target.unlocked) {
          await _switch(target.id, moved: true);
        }
      }
    } catch (e) {
      if (!mounted || generation != room.callGeneration) return;
      if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
        _timer?.cancel();
        await room.leaveRoom(notice: '已失去访问权限，请刷新服务器列表。');
        if (lobby.signedIn) await lobby.refresh();
      } else {
        setState(() => _problem = '频道同步失败，正在重试');
      }
    } finally {
      _loading = false;
    }
  }

  Future<void> _switch(String id, {bool moved = false}) async {
    if (_switching) return;
    final lobby = widget.lobby;
    final generation = lobby.room.callGeneration;
    setState(() => _switching = true);
    try {
      if (!moved) {
        final fresh = await widget.client.detail();
        if (!mounted || generation != lobby.room.callGeneration) return;
        setState(() => _detail = fresh);
        final channel = _channel(fresh, id);
        if (channel == null) {
          _notify(context, '频道已经删除');
          return;
        }
        if (!await authorizeVoiceChannel(context, widget.client, channel)) {
          return;
        }
      }
      if (mounted && generation == lobby.room.callGeneration) {
        await lobby.switchChannel(id, moved: moved);
      }
    } catch (e) {
      if (mounted) _notify(context, spaceError(e));
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lobby = widget.lobby;
    final space = lobby.spaces
        .where((s) => s.id == widget.client.id)
        .firstOrNull;
    final channels =
        _detail?.channels.where((c) => !c.isText).toList() ??
        const <VoiceChannel>[];
    return SizedBox(
      height: widget.compact ? 32 : 47,
      child: Row(
        children: [
          const SizedBox(width: 10),
          Expanded(
            child: _detail == null
                ? Text(_problem ?? '正在同步频道…', style: _caption)
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: channels.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 5),
                    itemBuilder: (_, i) {
                      final c = channels[i];
                      final selected = c.id == lobby.activeChannel;
                      return TextButton.icon(
                        key: ValueKey('voice-channel-${c.id}'),
                        onPressed: selected || _switching || !c.allowed
                            ? null
                            : () => _switch(c.id),
                        style: TextButton.styleFrom(
                          backgroundColor: selected
                              ? _accent
                              : Colors.transparent,
                          disabledForegroundColor: selected
                              ? dreamMint
                              : starlight.withValues(alpha: .55),
                          foregroundColor: starlight,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          minimumSize: Size.zero,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: Icon(
                          selected
                              ? Icons.graphic_eq_rounded
                              : !c.allowed || !c.unlocked
                              ? Icons.lock_outline_rounded
                              : Icons.volume_up_rounded,
                          size: 16,
                        ),
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 186),
                          child: Text(
                            '${c.name}  ${c.people}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (_problem != null && _detail != null)
            Tooltip(
              message: _problem!,
              child: const Icon(
                Icons.sync_problem_rounded,
                size: 16,
                color: dreamCoral,
              ),
            ),
          if (space != null)
            TextButton.icon(
              onPressed: _switching
                  ? null
                  : () => showSpacePanel(context, lobby, space),
              icon: const Icon(Icons.forum_outlined, size: 17),
              label: Text(
                _detail?.manages == true ? '频道与管理' : '频道与成员',
                style: const TextStyle(fontSize: 13),
              ),
            ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

/// Dashboard for a single team. A conversation is keyed to its channel, so
/// drafts, attachment previews and requests never carry across channels.
class SpacePanelView extends StatefulWidget {
  const SpacePanelView({
    super.key,
    required this.client,
    this.current,
    this.call,
  });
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
    unawaited(_refresh());
    _poll = Timer.periodic(
      const Duration(seconds: 6),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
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
      _problem = null;
    });
  }

  Future<void> _refresh() async {
    if (_busy || _refreshing) return;
    _refreshing = true;
    final revision = _revision;
    try {
      final data = await client.detail();
      if (mounted && revision == _revision) _apply(data);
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
    _frame.currentState?.closeDrawer();
    setState(() => _selected = c.id);
    if (c.allowed && !c.unlocked) {
      unawaited(_action(() => _unlockChannel(context, client, c)));
    }
  }

  Future<void> _join(VoiceChannel channel) async {
    if (_busy || channel.isText || channel.id == widget.current) return;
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
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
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
      if (mounted && deleted) Navigator.of(context).pop();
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
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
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
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      letterSpacing: .8,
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

  Widget _header(
    SpaceDetail? data, {
    required bool narrow,
    required bool short,
  }) {
    final name = data?.name.isNotEmpty == true ? data!.name : client.name;
    final invite = data?.inviteCode;
    final inline = !narrow && !short;
    return ColoredBox(
      color: nightPanel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: narrow ? 4 : 12,
              vertical: short ? 0 : 5,
            ),
            child: Row(
              children: [
                IconButton(
                  tooltip: widget.current == null ? '返回大厅' : '返回通话',
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                if (inline) ...[
                  const SizedBox(width: 6),
                  DreamAvatar(name, size: 34),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: moonlight,
                            fontWeight: FontWeight.w800,
                            fontSize: 18,
                          ),
                        ),
                      ),
                      if (data?.locked == true)
                        const Padding(
                          padding: EdgeInsets.only(left: 5),
                          child: Tooltip(
                            message: '加入服务器需要密码',
                            child: Icon(
                              Icons.lock_outline_rounded,
                              size: 16,
                              color: starlight,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (inline && invite != null) ...[
                  _joinId(invite),
                  const SizedBox(width: 10),
                ],
                if (widget.call case final room?) _callControls(room),
                if (inline || (data == null && widget.call == null))
                  IconButton(
                    tooltip: '刷新服务器',
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                if (data != null)
                  PopupMenuButton<String>(
                    enabled: !_busy,
                    tooltip: '服务器菜单',
                    icon: const Icon(Icons.more_horiz_rounded),
                    onSelected: (value) {
                      switch (value) {
                        case 'refresh':
                          _refresh();
                        case 'id':
                          _copyId(invite!);
                        case 'settings':
                          _action(() => _editServer(context, client, data));
                        case 'delete':
                          _deleteSpace(data);
                      }
                    },
                    itemBuilder: (_) => [
                      if (!inline)
                        const PopupMenuItem(
                          value: 'refresh',
                          child: Text('刷新服务器'),
                        ),
                      if (invite != null)
                        const PopupMenuItem(
                          value: 'id',
                          child: Text('复制加入 ID'),
                        ),
                      if (data.owner) ...[
                        const PopupMenuItem(
                          value: 'settings',
                          child: Text('服务器设置与身份'),
                        ),
                        const PopupMenuDivider(),
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text(
                            '删除服务器',
                            style: TextStyle(color: dreamCoral),
                          ),
                        ),
                      ],
                      if (inline && invite == null && !data.owner)
                        const PopupMenuItem(
                          value: 'refresh',
                          child: Text('刷新服务器'),
                        ),
                    ],
                  ),
              ],
            ),
          ),
          if (narrow && !short && invite != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _joinId(invite),
              ),
            ),
        ],
      ),
    );
  }

  Widget _channels(SpaceDetail data) {
    Widget section(String kind) {
      final text = kind == 'text';
      final channels = data.channels.where((item) => item.isText == text);
      final label = text ? '文字频道' : '语音频道';
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 10, top: 12, bottom: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '$label  ·  ${channels.length}',
                    style: const TextStyle(
                      color: starlight,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .4,
                    ),
                  ),
                ),
                if (data.manages)
                  IconButton(
                    tooltip: '新建$label',
                    onPressed: _busy ? null : () => _edit(kind: kind),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(
                      Icons.add_rounded,
                      color: starlight,
                      size: 20,
                    ),
                  ),
              ],
            ),
          ),
          if (channels.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('还没有频道', style: _caption),
            ),
          for (final c in channels) _channelRow(data, c),
        ],
      );
    }

    return ColoredBox(
      color: _sidebar,
      child: ListView(
        key: const PageStorageKey('space_channels'),
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
        children: [
          section('text'),
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Divider(height: 1, color: nightLine),
          ),
          section('voice'),
        ],
      ),
    );
  }

  Widget _channelRow(SpaceDetail data, VoiceChannel c) {
    final selected = _selected == c.id;
    final here = widget.current == c.id;
    final raised = selected
        ? dreamMint
        : here
        ? dreamLilac
        : moonlight;
    final present = data.members.where((m) => m.channel == c.id && !m.blocked);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: selected ? _accent : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: ValueKey('space_channel_${c.id}'),
          onTap: _busy ? null : () => _select(c),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      c.isText
                          ? Icons.tag_rounded
                          : here
                          ? Icons.graphic_eq_rounded
                          : Icons.volume_up_rounded,
                      size: 18,
                      color: selected || here ? raised : starlight,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        c.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: c.allowed ? raised : starlight,
                        ),
                      ),
                    ),
                    if (!c.allowed || c.locked || c.access != 'member')
                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Tooltip(
                          message: !c.allowed
                              ? '身份受限'
                              : !c.unlocked
                              ? '需要频道密码'
                              : c.locked
                              ? '已解锁'
                              : '限制身份',
                          child: Icon(
                            !c.allowed || !c.unlocked
                                ? Icons.lock_outline_rounded
                                : c.locked
                                ? Icons.lock_open_rounded
                                : Icons.shield_outlined,
                            size: 15,
                            color: starlight,
                          ),
                        ),
                      ),
                    if (!c.isText)
                      Padding(
                        padding: const EdgeInsets.only(left: 7),
                        child: Text(
                          '${c.people}',
                          style: TextStyle(
                            fontSize: 12,
                            color: c.people > 0 ? dreamMint : starlight,
                          ),
                        ),
                      ),
                  ],
                ),
                if (!c.isText && c.allowed && c.unlocked && present.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: 26, top: 5),
                    child: Text(
                      present.map((m) => m.name).join('、'),
                      style: _caption,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _conversation(
    SpaceDetail data, {
    required bool narrow,
    required bool rosterDrawer,
    required bool short,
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
        Material(
          color: nightBase,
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
                    icon: const Icon(Icons.menu_rounded),
                  ),
                if (c != null && !narrow) ...[
                  Icon(
                    c.isText ? Icons.tag_rounded : Icons.volume_up_rounded,
                    size: 21,
                    color: dreamMint,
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
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            minimumSize: const Size(64, 36),
                          ),
                          onPressed: here || _busy ? null : () => _join(c),
                          icon: const Icon(Icons.headphones_rounded, size: 17),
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
                if (rosterDrawer)
                  IconButton(
                    tooltip: '成员与权限',
                    onPressed: () => _frame.currentState?.openEndDrawer(),
                    icon: const Icon(Icons.people_alt_outlined),
                  ),
              ],
            ),
          ),
        ),
        const Divider(height: 1, color: nightLine),
        Expanded(
          child: canOpen
              ? ChannelChat(
                  key: ValueKey((client.id, c.id)),
                  client: client,
                  channel: c.id,
                  self: data.self,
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

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return LayoutBuilder(
      builder: (context, size) {
        final narrow = size.maxWidth < 710;
        final rosterDrawer = size.maxWidth < 980;
        final leftWidth = (size.maxWidth * .218).clamp(214.0, 292.0);
        final rightWidth = (size.maxWidth * .225).clamp(235.0, 312.0);
        final roster = data == null
            ? null
            : _SpacePeople(
                data: data,
                client: client,
                busy: _busy,
                onAction: _action,
              );
        return Scaffold(
          key: _frame,
          backgroundColor: nightBase,
          drawer: narrow && data != null
              ? Drawer(child: SafeArea(child: _channels(data)))
              : null,
          endDrawer: rosterDrawer && roster != null
              ? Drawer(child: SafeArea(child: roster))
              : null,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, bounds) {
                final short = bounds.maxHeight < 394;
                return Column(
                  children: [
                    if (bounds.maxHeight >= 236 || data == null)
                      _header(data, narrow: narrow, short: short),
                    if (_problem != null)
                      ColoredBox(
                        color: const Color(0xff362031),
                        child: Row(
                          children: [
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                _problem!,
                                style: const TextStyle(
                                  color: dreamCoral,
                                  fontSize: 13,
                                ),
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                              ),
                            ),
                            TextButton(
                              onPressed: _refresh,
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      ),
                    const Divider(height: 1, color: nightLine),
                    Expanded(
                      child: data == null
                          ? Center(
                              child: _problem == null
                                  ? const CircularProgressIndicator()
                                  : null,
                            )
                          : Row(
                              children: [
                                if (!narrow) ...[
                                  SizedBox(
                                    width: leftWidth,
                                    child: _channels(data),
                                  ),
                                  const VerticalDivider(
                                    width: 1,
                                    color: nightLine,
                                  ),
                                ],
                                Expanded(
                                  child: _conversation(
                                    data,
                                    narrow: narrow,
                                    rosterDrawer: rosterDrawer,
                                    short: short,
                                  ),
                                ),
                                if (!rosterDrawer) ...[
                                  const VerticalDivider(
                                    width: 1,
                                    color: nightLine,
                                  ),
                                  SizedBox(width: rightWidth, child: roster),
                                ],
                              ],
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}
