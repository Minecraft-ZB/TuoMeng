import 'dart:async';
import 'package:flutter/material.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'latency.dart';
import 'space_shared.dart';
import 'space_forms.dart';

typedef MemberCommand = Future<void> Function(Future<SpaceDetail?> Function());

/// Both the stage and roster use exactly the same visibility rules and
/// confirmation dialogs. All permissions are checked again by the server.
class SpaceMemberActions {
  const SpaceMemberActions(
    this.context,
    this.client,
    this.data,
    this.call,
    this.onAction, {
    this.former = false,
  });
  final BuildContext context;
  final SpaceClient client;
  final SpaceDetail data;
  final VoiceRoomController? call;
  final MemberCommand onAction;
  final bool former;

  Future<void> profile(SpaceMember m) async {
    final tag = m.id.length <= 8 ? m.id : m.id.substring(m.id.length - 8);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Row(
          children: [
            DreamAvatar(m.name, photo: client.portrait(m), size: 48),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                m.name,
                style: TextStyle(fontSize: 18, color: memberNameColor(m)),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText('账号尾号 $tag', style: spaceCaption),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final role in [
                  former
                      ? '已离开'
                      : m.blocked
                      ? '已拉黑'
                      : m.badge,
                  ...m.roles,
                ])
                  Chip(
                    label: Text(
                      role,
                      style: TextStyle(color: memberNameColor(m)),
                    ),
                  ),
              ],
            ),
            if (m.channel != null && data.nameOf(m.channel) != null)
              Text('语音 · ${data.nameOf(m.channel)}'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _change(SpaceMember m, String action) async {
    bool? enabled;
    int? minutes;
    String? destination;
    switch (action) {
      case 'roles':
        await onAction(() => assignSpaceRoles(context, client, data, m));
        return;
      case 'move':
        final channels = data.channels.where(
          (c) => !c.isText && c.allowed && c.unlocked,
        );
        destination = await showDialog<String>(
          context: context,
          builder: (ctx) => SimpleDialog(
            title: Text('将 ${m.name} 移至'),
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                child: Text('对方需要有进入权限。转入后会默认闭麦。', style: spaceCaption),
              ),
              for (final c in channels)
                if (c.id != m.channel || m.pending != null)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(ctx, c.id),
                    child: Text(c.id == m.channel ? '撤销调动' : c.name),
                  ),
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
            ],
          ),
        );
        if (destination == null) return;
      case 'admin':
        enabled = m.role != 'admin';
        if (enabled &&
            !await confirmSpaceAction(
              context,
              '授予管理员权限？',
              '${m.name} 将能管理频道，管理、移动或拉黑普通成员，并查看离开名单。',
              '授予权限',
            )) {
          return;
        }
      case 'transferOwner':
        if (!data.owner || data.name.isEmpty) return;
        var confirmation = '';
        await onAction(
          () => showSpaceEditor<SpaceDetail>(
            context,
            title: '转让服务器给 ${m.name}？',
            danger: true,
            submitLabel: '确认转让',
            fields: (change, submit) => [
              Text('房主将变成 ${m.name}，对方可管理所有成员和删除服务器。请输入「${data.name}」确认。'),
              const SizedBox(height: 14),
              TextField(
                key: const Key('ownership_name'),
                autofocus: true,
                onChanged: (v) => change(() => confirmation = v),
                decoration: const InputDecoration(labelText: '服务器名称'),
              ),
            ],
            enabled: () => confirmation == data.name,
            save: () =>
                client.member(m.id, 'transferOwner', confirmName: confirmation),
          ),
        );
        return;
      case 'kick':
      case 'disconnect':
        final kick = action == 'kick';
        if (!await confirmSpaceAction(
          context,
          kick ? '将 ${m.name} 移出服务器？' : '将 ${m.name} 移出语音？',
          kick ? '对方需要重新加入才能查看频道历史。仍可以使用有效邀请重新加入。' : '仅断开这次通话，对方仍可重新加入。',
          kick ? '移出服务器' : '移出语音',
          danger: true,
        )) {
          return;
        }
      case 'deafen':
        enabled = !m.deafened;
      case 'voiceMute15':
      case 'textMute15':
        minutes = 15;
        action = action.startsWith('voice') ? 'voiceMute' : 'textMute';
        enabled = true;
      case 'voiceMute':
        enabled = !m.voiceMuted;
      case 'textMute':
        enabled = !m.textMuted;
      case 'block':
        enabled = !m.blocked;
        if (enabled &&
            !await confirmSpaceAction(
              context,
              '拉黑 ${m.name}？',
              '此账号会被移出语音，也无法再加入、读取历史或下载文件。之前保存到本机的副本仍会保留。',
              '拉黑',
              danger: true,
            )) {
          return;
        }
    }
    if (!context.mounted) return;
    await onAction(
      () => client.member(
        m.id,
        action,
        enabled: enabled,
        minutes: minutes,
        channelId: destination,
      ),
    );
  }

  List<PopupMenuEntry<String>> items(SpaceMember m, bool volume) {
    final mayMove =
        m.channel != null &&
        data.channels.any(
          (c) =>
              !c.isText &&
              c.allowed &&
              c.unlocked &&
              (c.id != m.channel || m.pending != null),
        );
    final room = call;
    return [
      if (volume && room != null && m.participant != null)
        _VolumeEntry(room, m.participant!),
      const PopupMenuItem(value: 'profile', child: Text('查看名片')),
      if (data.mayManage(m)) ...[
        if (volume) const PopupMenuDivider(),
        if (!m.blocked && !former) ...[
          if (data.owner && data.roles.isNotEmpty)
            const PopupMenuItem(value: 'roles', child: Text('分配身份')),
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
          if (!m.voiceMuted)
            const PopupMenuItem(
              value: 'voiceMute15',
              child: Text('禁止开麦 15 分钟'),
            ),
          if (!m.textMuted)
            const PopupMenuItem(value: 'textMute15', child: Text('文字禁言 15 分钟')),
          PopupMenuItem(
            value: 'deafen',
            child: Text(m.deafened ? '解除强制闭耳' : '强制闭耳'),
          ),
          if (mayMove)
            const PopupMenuItem(value: 'move', child: Text('移动到其他频道')),
          if (m.channel != null)
            const PopupMenuItem(value: 'disconnect', child: Text('移出语音')),
          const PopupMenuDivider(),
          if (data.owner && data.name.isNotEmpty)
            const PopupMenuItem(value: 'transferOwner', child: Text('转让房主')),
          const PopupMenuItem(value: 'kick', child: Text('移出服务器')),
        ],
        PopupMenuItem(
          value: 'block',
          child: Text(
            m.blocked ? '解除拉黑' : '拉黑此账号',
            style: const TextStyle(color: dreamCoral),
          ),
        ),
      ],
    ];
  }

  void openVolume(SpaceMember m) {
    final call = this.call;
    if (call == null || m.participant == null) return;
    final person = call.members
        .where((v) => v.participantId == m.participant && !v.isLocal)
        .firstOrNull;
    if (person != null) {
      unawaited(
        showVoiceVolume(
          context,
          call,
          person,
          name: m.name,
          photo: client.portrait(m),
        ),
      );
    }
  }

  void select(SpaceMember m, String action) {
    if (!context.mounted) return;
    if (action == 'profile') {
      unawaited(profile(m));
    } else if (data.mayManage(m)) {
      unawaited(_change(m, action));
    }
  }

  Future<void> openMenu(SpaceMember m, Offset global, bool volume) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final point = overlay.globalToLocal(global);
    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        point & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: items(m, volume),
      color: channelBase,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
    );
    if (value != null && context.mounted) select(m, value);
  }
}

class _VolumeEntry extends PopupMenuEntry<String> {
  _VolumeEntry(this.room, this.participant) : generation = room.callGeneration;
  final VoiceRoomController room;
  final String participant;
  final int generation;
  @override
  double get height => room.bridge.platformName == 'windows' ? 91 : 171;
  @override
  bool represents(String? value) => false;
  @override
  State<_VolumeEntry> createState() => _VolumeEntryState();
}

class _VolumeEntryState extends State<_VolumeEntry> {
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    child: ListenableBuilder(
      listenable: widget.room,
      builder: (_, _) {
        final current = widget.room.members
            .where((m) => m.participantId == widget.participant && !m.isLocal)
            .firstOrNull;
        if (current == null || widget.room.callGeneration != widget.generation) {
          return const Text('已离开语音');
        }
        return SizedBox(
          width: 228,
          child: RoomVolume(controller: widget.room, member: current),
        );
      },
    ),
  );
}
