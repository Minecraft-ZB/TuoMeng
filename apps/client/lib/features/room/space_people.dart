part of 'space_panel.dart';

class _SpacePeople extends StatefulWidget {
  const _SpacePeople({
    required this.client,
    required this.data,
    required this.busy,
    required this.onAction,
  });
  final SpaceClient client;
  final SpaceDetail data;
  final bool busy;
  final Future<void> Function(Future<SpaceDetail?> Function()) onAction;

  @override
  State<_SpacePeople> createState() => _SpacePeopleState();
}

enum _Group { members, former, blocked }

class _SpacePeopleState extends State<_SpacePeople> {
  String _query = '';
  _Group _group = _Group.members;
  SpaceDetail get data => widget.data;

  @override
  void didUpdateWidget(_SpacePeople oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!data.manages) _group = _Group.members;
  }

  Future<void> _change(SpaceMember m, String action) async {
    bool? enabled;
    String? destination;
    switch (action) {
      case 'roles':
        await widget.onAction(
          () => _assignRoles(context, widget.client, data, m),
        );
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
                child: Text('对方需要有进入权限。转入后会默认闭麦。', style: _caption),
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
            !await _confirm(
              context,
              '授予管理员权限？',
              '${m.name} 将能管理频道，管理、移动或拉黑普通成员，并查看离开名单。',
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
              context,
              '拉黑 ${m.name}？',
              '此账号会被移出语音，也无法再加入、读取历史或下载文件。之前保存到本机的副本仍会保留。',
              '拉黑',
              danger: true,
            )) {
          return;
        }
    }
    if (!mounted) return;
    await widget.onAction(
      () => widget.client.member(
        m.id,
        action,
        enabled: enabled,
        channelId: destination,
      ),
    );
  }

  Widget _menu(SpaceMember m) {
    final mayMove =
        m.channel != null &&
        data.channels.any(
          (c) =>
              !c.isText &&
              c.allowed &&
              c.unlocked &&
              (c.id != m.channel || m.pending != null),
        );
    return PopupMenuButton<String>(
      tooltip: '管理 ${m.name}',
      enabled: !widget.busy,
      onSelected: (v) => _change(m, v),
      icon: const Icon(Icons.more_vert_rounded, size: 18, color: starlight),
      padding: EdgeInsets.zero,
      itemBuilder: (_) => [
        if (!m.blocked) ...[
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
          if (mayMove)
            const PopupMenuItem(value: 'move', child: Text('移动到其他频道')),
          const PopupMenuDivider(),
        ],
        PopupMenuItem(
          value: 'block',
          child: Text(
            m.blocked ? '解除拉黑' : '拉黑此账号',
            style: const TextStyle(color: dreamCoral),
          ),
        ),
      ],
    );
  }

  Widget _person(SpaceMember m, {required bool former}) {
    final here = m.channel != null && !former && !m.blocked;
    final status = former
        ? '已离开'
        : m.blocked
        ? '已拉黑'
        : [
            m.badge,
            if (here) data.nameOf(m.channel) ?? '在语音中',
            if (m.pending != null) '正移至 ${data.nameOf(m.pending) ?? '其他频道'}',
            if (m.voiceMuted) '禁麦',
            if (m.textMuted) '文字禁言',
            ...m.roles,
          ].join(' · ');
    final canManage = !former && data.mayManage(m);
    final who = m.id == data.self ? '${m.name}（我）' : m.name;
    return Padding(
      padding: EdgeInsets.fromLTRB(14, 8, canManage ? 3 : 14, 8),
      child: Row(
        children: [
          Stack(
            children: [
              DreamAvatar(m.name, size: 34),
              if (here)
                const Positioned(
                  right: 0,
                  bottom: 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _sidebar,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(1),
                      child: Icon(
                        Icons.graphic_eq_rounded,
                        size: 13,
                        color: dreamMint,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Tooltip(
              message: '$who\n$status',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    who,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: former || m.blocked
                          ? starlight
                          : m.role == 'owner'
                          ? dreamMint
                          : m.role == 'admin'
                          ? dreamLilac
                          : moonlight,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: _caption,
                  ),
                ],
              ),
            ),
          ),
          if (canManage) _menu(m),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final members = data.members.where((m) => !m.blocked);
    final former = _group == _Group.former;
    final blocked = data.members.where((m) => m.blocked);
    final heading = switch (_group) {
      _Group.members => '成员 ${members.length}',
      _Group.former => '已离开 ${data.formerMembers.length}',
      _Group.blocked => '已拉黑 ${blocked.length}',
    };
    final rows = switch (_group) {
      _Group.members => members,
      _Group.former =>
        data.manages ? data.formerMembers : const <SpaceMember>[],
      _Group.blocked => data.manages ? blocked : const <SpaceMember>[],
    };
    final visible = rows
        .where(
          (person) =>
              _query.isEmpty ||
              person.name.toLowerCase().contains(_query) ||
              person.roles.any((role) => role.toLowerCase().contains(_query)),
        )
        .toList();
    return ColoredBox(
      color: _sidebar,
      child: LayoutBuilder(
        builder: (context, box) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 6, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          heading,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                          ),
                        ),
                        Text('累计 ${data.totalMembers} 人来过', style: _caption),
                      ],
                    ),
                  ),
                  if (data.manages)
                    PopupMenuButton<_Group>(
                      tooltip: '成员与来访记录',
                      initialValue: _group,
                      onSelected: (group) => setState(() => _group = group),
                      icon: const Icon(
                        Icons.manage_history_rounded,
                        size: 21,
                        color: starlight,
                      ),
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: _Group.members,
                          child: Text('当前成员 · ${members.length}'),
                        ),
                        PopupMenuItem(
                          value: _Group.former,
                          child: Text('已离开 · ${data.formerMembers.length}'),
                        ),
                        PopupMenuItem(
                          value: _Group.blocked,
                          child: Text('已拉黑 · ${blocked.length}'),
                        ),
                      ],
                    ),
                ],
              ),
            ),
            if (box.maxHeight > 220)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: TextField(
                  key: const Key('space_member_search'),
                  onChanged: (s) =>
                      setState(() => _query = s.trim().toLowerCase()),
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    hintText: '搜索成员或身份',
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                    prefixIcon: Icon(Icons.search_rounded, size: 18),
                    prefixIconConstraints: BoxConstraints(minWidth: 36),
                  ),
                ),
              ),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Text(
                        _query.isEmpty ? '暂无记录' : '没有匹配的成员',
                        style: _caption,
                      ),
                    )
                  : ListView.builder(
                      key: ValueKey(_group),
                      itemCount: visible.length,
                      itemBuilder: (_, i) =>
                          _person(visible[i], former: former),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
