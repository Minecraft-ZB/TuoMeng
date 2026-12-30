import 'dart:async';
import 'package:flutter/material.dart';

import '../../core/lobby_controller.dart';
import '../../core/models.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'channel_chat.dart';

/// Channel switching is explicit. The management dialog can also be opened
/// without joining voice, so chat does not need microphone permission.
Future<void> showSpacePanel(
  BuildContext context,
  LobbyController lobby,
  Space space,
) async {
  final live = lobby.room.isSpaceCall && lobby.activeSpace?.id == space.id;
  final generation = lobby.room.callGeneration;
  final choice = await showDialog<String>(
    context: context,
    builder: (_) => _SpacePanel(
      client: lobby.access(space),
      current: live ? lobby.activeChannel : null,
    ),
  );
  if (choice == null ||
      generation != lobby.room.callGeneration ||
      !lobby.signedIn) {
    return;
  }
  if (live) {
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
      if (!mounted || generation != room.callGeneration) return;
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
        await _switch(me.pending!, moved: true);
      }
    } catch (e) {
      if (!mounted || generation != room.callGeneration) return;
      if (e is ApiException && (e.statusCode == 403 || e.statusCode == 401)) {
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

  Future<void> _switch(String channel, {bool moved = false}) async {
    if (_switching) return;
    _switching = true;
    try {
      await widget.lobby.switchChannel(channel, moved: moved);
    } finally {
      _switching = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final lobby = widget.lobby;
    final space = lobby.spaces
        .where((s) => s.id == widget.client.id)
        .firstOrNull;
    final height = widget.compact ? 32.0 : 47.0;
    return SizedBox(
      height: height,
      child: Row(
        children: [
          const SizedBox(width: 10),
          Expanded(
            child: _detail == null
                ? Text(
                    _problem ?? '正在同步频道…',
                    style: const TextStyle(color: starlight, fontSize: 12),
                  )
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    itemCount: _detail!.channels.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 5),
                    itemBuilder: (_, i) {
                      final c = _detail!.channels[i];
                      final selected = c.id == lobby.activeChannel;
                      return TextButton.icon(
                        key: ValueKey('voice-channel-${c.id}'),
                        onPressed: selected ? null : () => _switch(c.id),
                        style: TextButton.styleFrom(
                          backgroundColor: selected
                              ? const Color(0xff173b40)
                              : Colors.transparent,
                          disabledForegroundColor: dreamMint,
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
                              : Icons.tag_rounded,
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
              onPressed: () => showSpacePanel(context, lobby, space),
              icon: const Icon(Icons.tune_rounded, size: 17),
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

class _SpacePanel extends StatefulWidget {
  const _SpacePanel({required this.client, required this.current});
  final SpaceClient client;
  final String? current;
  @override
  State<_SpacePanel> createState() => _SpacePanelState();
}

class _SpacePanelState extends State<_SpacePanel> {
  SpaceDetail? _data;
  String? _error;
  bool _busy = false;
  SpaceClient get client => widget.client;
  @override
  void initState() {
    super.initState();
    unawaited(_run(client.detail));
  }

  Future<void> _run(Future<SpaceDetail> Function() job) async {
    if (_busy || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next = await job();
      if (mounted) setState(() => _data = next);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = spaceError(e);
          if (e is ApiException && [401, 403, 404].contains(e.statusCode)) {
            _data = null;
          }
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String copy, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(copy),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _name([VoiceChannel? channel]) async {
    String value = channel?.name ?? '';
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (value.trim().isNotEmpty) Navigator.pop(ctx, value.trim());
        }

        return AlertDialog(
          title: Text(channel == null ? '新建子频道' : '修改频道名称'),
          content: TextFormField(
            autofocus: true,
            initialValue: value,
            maxLength: 40,
            onChanged: (s) => value = s,
            onFieldSubmitted: (_) => submit(),
            decoration: const InputDecoration(hintText: '例如  排位小队'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: submit,
              child: Text(channel == null ? '创建' : '保存'),
            ),
          ],
        );
      },
    );
    if (name != null && mounted) {
      await _run(
        () => client.channel(
          channel == null ? 'create' : 'rename',
          name: name,
          channelId: channel?.id,
        ),
      );
    }
  }

  Future<void> _remove(VoiceChannel channel) async {
    if (await _confirm(
      '删除「${channel.name}」？',
      '删除会永久清除这个频道的聊天记录和附件。有人通话时无法删除，有历史消息时仅房主能删除。',
      '删除频道',
    )) {
      await _run(
        () => client.channel(
          'delete',
          channelId: channel.id,
          confirmHistory: true,
        ),
      );
    }
  }

  void _openChat(VoiceChannel c) {
    final data = _data!;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
        child: SizedBox(
          width: 580,
          height: 660,
          child: Column(
            children: [
              Row(
                children: [
                  const SizedBox(width: 16),
                  const Icon(Icons.tag_rounded, color: dreamMint, size: 20),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      c.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const Divider(height: 1, color: nightLine),
              Expanded(
                child: ChannelChat(
                  client: client,
                  channel: c.id,
                  self: data.self,
                  title: '聊天记录',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _change(SpaceMember m, String action) async {
    bool? enabled;
    String? destination;
    switch (action) {
      case 'move':
        destination = await showDialog<String>(
          context: context,
          builder: (ctx) => SimpleDialog(
            title: Text('将 ${m.name} 移至'),
            children: [
              for (final c in _data!.channels)
                if (c.id != m.channel || m.pending != null)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(ctx, c.id),
                    child: Text(c.id == m.channel ? '撤销调动' : '# ${c.name}'),
                  ),
            ],
          ),
        );
        if (destination == null) return;
      case 'admin':
        enabled = m.role != 'admin';
        if (enabled &&
            !await _confirm(
              '授予管理员权限？',
              '${m.name} 将可以管理频道、调整普通成员的语音和文字权限、移动或拉黑普通成员。',
              '授予权限',
            )) {
          return;
        }
      case 'voiceMute':
        enabled = !m.voiceMuted;
      case 'textMute':
        enabled = !m.textMuted;
      case 'block':
        enabled = !m.blocked;
        if (enabled &&
            !await _confirm(
              '拉黑 ${m.name}？',
              '此账号会被移出语音，也无法再加入、读取历史或下载文件。之前保存到本机的副本仍会保留。',
              '拉黑',
            )) {
          return;
        }
    }
    if (mounted) {
      await _run(
        () => client.member(
          m.id,
          action,
          enabled: enabled,
          channelId: destination,
        ),
      );
    }
  }

  Widget _channels(SpaceDetail data) => ListView(
    padding: const EdgeInsets.symmetric(vertical: 9),
    children: [
      if (data.manages)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: OutlinedButton.icon(
            onPressed: _busy ? null : () => _name(),
            icon: const Icon(Icons.add_rounded),
            label: const Text('新建子频道'),
          ),
        ),
      for (final c in data.channels)
        ListTile(
          contentPadding: const EdgeInsets.only(left: 16, right: 4),
          title: Text(
            c.name,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${c.people} 人在语音${c.isDefault ? ' · 默认' : ''}',
            style: const TextStyle(fontSize: 12, color: starlight),
          ),
          onTap: () => _openChat(c),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: '查看频道聊天',
                onPressed: () => _openChat(c),
                icon: const Icon(Icons.chat_bubble_outline_rounded, size: 19),
              ),
              TextButton(
                onPressed: _busy || widget.current == c.id
                    ? null
                    : () => Navigator.pop(context, c.id),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(48, 40),
                ),
                child: Text(widget.current == c.id ? '当前' : '加入语音'),
              ),
              if (data.manages)
                PopupMenuButton<String>(
                  enabled: !_busy,
                  tooltip: '调整频道',
                  onSelected: (v) => v == 'rename' ? _name(c) : _remove(c),
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'rename', child: Text('修改名称')),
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
            ],
          ),
        ),
    ],
  );

  Widget _members(SpaceDetail data) => ListView.builder(
    itemCount: data.members.length,
    itemBuilder: (_, index) {
      final m = data.members[index];
      final who = m.id == data.self ? '${m.name}（我）' : m.name;
      final status = [
        m.badge,
        if (m.blocked) '已拉黑',
        if (m.voiceMuted) '禁麦',
        if (m.textMuted) '文字禁言',
        if (m.channel != null) data.nameOf(m.channel) ?? '在线',
        if (m.pending != null) '正移至 ${data.nameOf(m.pending) ?? "其他频道"}',
      ];
      return ListTile(
        leading: DreamAvatar(m.name, size: 36),
        title: Text(who, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          status.join(' · '),
          style: TextStyle(
            fontSize: 12,
            color: m.blocked ? dreamCoral : starlight,
          ),
        ),
        trailing: !data.mayManage(m)
            ? null
            : PopupMenuButton<String>(
                tooltip: '管理 ${m.name}',
                enabled: !_busy,
                onSelected: (v) => _change(m, v),
                itemBuilder: (_) => [
                  if (!m.blocked) ...[
                    if (data.owner)
                      PopupMenuItem(
                        value: 'admin',
                        child: Text(m.role == 'admin' ? '撤销管理员' : '设为管理员'),
                      ),
                    PopupMenuItem(
                      value: 'voiceMute',
                      child: Text(m.voiceMuted ? '允许开麦' : '禁止开麦'),
                    ),
                    PopupMenuItem(
                      value: 'textMute',
                      child: Text(m.textMuted ? '解除文字禁言' : '文字禁言'),
                    ),
                    if (m.channel != null && data.channels.length > 1)
                      const PopupMenuItem(
                        value: 'move',
                        child: Text('移动到其他频道'),
                      ),
                  ],
                  PopupMenuItem(
                    value: 'block',
                    child: Text(
                      m.blocked ? '解除拉黑' : '拉黑此账号',
                      style: const TextStyle(color: dreamCoral),
                    ),
                  ),
                ],
              ),
      );
    },
  );
  @override
  Widget build(BuildContext context) {
    final data = _data;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      child: SizedBox(
        width: 550,
        height: 580,
        child: DefaultTabController(
          length: 2,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 10, 6, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        client.name,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新',
                      onPressed: _busy ? null : () => _run(client.detail),
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              const TabBar(
                tabs: [
                  Tab(text: '语音与聊天'),
                  Tab(text: '成员与权限'),
                ],
              ),
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: dreamCoral),
                  ),
                ),
              if (data != null)
                Expanded(
                  child: TabBarView(
                    children: [_channels(data), _members(data)],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
