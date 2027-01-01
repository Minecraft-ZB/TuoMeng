import 'package:flutter/material.dart';

import '../../core/lobby_controller.dart';
import '../../core/portraits.dart';
import '../dream_ui.dart';
import '../space_join_id.dart';
import 'server_rail.dart';

class ServerListItem extends StatelessWidget {
  const ServerListItem({
    super.key,
    required this.space,
    required this.photo,
    required this.wide,
    required this.busy,
    required this.onOpen,
    required this.onVoice,
    required this.onAction,
  });
  final Space space;
  final Portrait? photo;
  final bool wide, busy;
  final VoidCallback onOpen, onVoice;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final s = space;
    final details = Row(
      children: [
        ServerMark(space: s, size: wide ? 46 : 36, photo: photo),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Tooltip(
                message: s.name,
                child: Row(
                  children: [
                    if (s.locked)
                      const Padding(
                        padding: EdgeInsets.only(right: 5),
                        child: Tooltip(
                          message: '加入需密码',
                          child: Icon(
                            Icons.lock_rounded,
                            size: 16,
                            color: dreamLilac,
                          ),
                        ),
                      ),
                    Flexible(
                      child: Text(
                        s.name,
                        maxLines: wide ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 17,
                          color: moonlight,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${s.members} 位成员 · 累计 ${s.totalMembers} 人${s.owner
                    ? ' · 房主'
                    : s.admin
                    ? ' · 管理员'
                    : ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: starlight),
              ),
              if (wide && s.invite != null) _joinId(context),
            ],
          ),
        ),
      ],
    );
    final menu = PopupMenuButton<String>(
      tooltip: '服务器管理',
      enabled: !busy,
      onSelected: onAction,
      icon: const Icon(Icons.more_horiz_rounded, color: starlight),
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'folder', child: Text('整理服务器分组')),
        if (s.invite != null) ...const [
          PopupMenuItem(value: 'code', child: Text('复制加入 ID')),
          PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
        ],
        if (s.owner) ...[
          const PopupMenuItem(value: 'appearance', child: Text('服务器名称与头像')),
          const PopupMenuItem(value: 'rotate', child: Text('更换邀请码')),
          const PopupMenuItem(
            value: 'delete',
            child: Text('删除服务器', style: TextStyle(color: dreamCoral)),
          ),
        ] else
          const PopupMenuItem(value: 'leave', child: Text('退出服务器')),
      ],
    );
    final invite = OutlinedButton.icon(
      onPressed: busy ? null : () => onAction('link'),
      icon: const Icon(Icons.person_add_alt_rounded, size: 17),
      label: const Text('邀请好友'),
      style: OutlinedButton.styleFrom(
        padding: EdgeInsets.symmetric(horizontal: wide ? 16 : 5),
        foregroundColor: moonlight,
        minimumSize: const Size(0, 42),
      ),
    );
    final talk = FilledButton.icon(
      onPressed: busy ? null : onVoice,
      icon: const SoundGlyph(size: 16),
      label: const Text('加入语音'),
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFF163B40),
        foregroundColor: dreamMint,
        minimumSize: const Size(0, 42),
        padding: EdgeInsets.symmetric(horizontal: wide ? 18 : 5),
      ),
    );
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: busy ? null : onOpen,
        child: Padding(
          padding: EdgeInsets.fromLTRB(wide ? 22 : 15, 16, wide ? 10 : 15, 16),
          child: wide
              ? Row(
                  children: [
                    Expanded(child: details),
                    if (s.invite != null) ...[
                      invite,
                      const SizedBox(width: 12),
                    ],
                    talk,
                    const SizedBox(width: 4),
                    menu,
                  ],
                )
              : Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: details),
                        menu,
                      ],
                    ),
                    if (s.invite != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _joinId(context),
                      ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        if (s.invite != null) ...[
                          Expanded(child: invite),
                          const SizedBox(width: 10),
                        ],
                        Expanded(child: talk),
                      ],
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _joinId(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 7),
    child: SpaceJoinIdChip(
      space.invite!,
      actionKey: ValueKey('join-id-${space.id}'),
      onCopy: busy ? null : () => onAction('code'),
      large: MediaQuery.sizeOf(context).width < 740,
    ),
  );
}
