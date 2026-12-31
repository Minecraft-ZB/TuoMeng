part of 'space_panel.dart';

const _peopleBase = Color(0xff202128);
const _peopleSub = TextStyle(
  fontSize: 11.5,
  color: workspaceSubtle,
  height: 1.25,
);

class _SpacePeople extends StatefulWidget {
  const _SpacePeople({
    required this.client,
    required this.data,
    required this.busy,
    required this.onAction,
    this.call,
  });
  final VoiceRoomController? call;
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

  List<PopupMenuEntry<String>> _menuItems(SpaceMember m, bool volume) {
    final mayMove =
        m.channel != null &&
        data.channels.any(
          (c) =>
              !c.isText &&
              c.allowed &&
              c.unlocked &&
              (c.id != m.channel || m.pending != null),
        );
    return [
      if (volume) const PopupMenuItem(value: 'volume', child: Text('调整收听音量')),
      if (data.mayManage(m)) ...[
        if (volume) const PopupMenuDivider(),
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
    ];
  }

  void _openVolume(SpaceMember m) {
    final call = widget.call;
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
          photo: widget.client.portrait(m),
        ),
      );
    }
  }

  void _select(SpaceMember m, String action) {
    if (!mounted || widget.busy) return;
    if (action == 'volume') {
      _openVolume(m);
    } else if (data.mayManage(m)) {
      unawaited(_change(m, action));
    }
  }

  Future<void> _contextMenu(SpaceMember m, Offset global, bool volume) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final point = overlay.globalToLocal(global);
    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        point & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: _menuItems(m, volume),
      color: channelBase,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
    );
    if (value != null && mounted) _select(m, value);
  }

  Widget _avatar(SpaceMember person, RoomMemberView? live, bool online) {
    final deaf = live?.isDeafened == true;
    final muted =
        live?.isMuted == true || live?.isHostMuted == true || person.voiceMuted;
    final speaking = live?.isSpeaking == true && !muted && !deaf;
    final state = deaf
        ? '已闭耳'
        : muted
        ? '已闭麦'
        : speaking
        ? '正在说话'
        : '在语音中';
    return Stack(
      clipBehavior: Clip.none,
      children: [
        AnimatedContainer(
          duration: Duration(milliseconds: speaking ? 30 : 145),
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              width: 1.6,
              color: speaking ? voiceGreen : Colors.transparent,
            ),
          ),
          child: VoiceAvatar(
            person.name,
            device: online ? live?.deviceKind ?? person.deviceKind : null,
            size: 30,
            photo: widget.client.portrait(person),
          ),
        ),
        if (online)
          Positioned(
            left: 0,
            bottom: 0,
            child: Tooltip(
              message: state,
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: _peopleBase,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    deaf
                        ? Icons.headset_off_rounded
                        : muted
                        ? Icons.mic_off_rounded
                        : speaking
                        ? Icons.graphic_eq_rounded
                        : Icons.circle,
                    size: deaf || muted || speaking ? 12 : 9,
                    color: deaf || muted ? dreamCoral : voiceGreen,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _person(SpaceMember m, RoomMemberView? live) {
    final former = _group == _Group.former;
    final online = m.channel != null && !former && !m.blocked;
    final volume = online && live != null && !live.isLocal;
    final manages = !former && data.mayManage(m);
    final actions = (volume || manages) && !widget.busy;
    final name = m.id == data.self ? '${m.name}（我）' : m.name;
    final status = former
        ? '已离开'
        : m.blocked
        ? '已拉黑'
        : [
            if (m.pending != null)
              '正移至 ${data.nameOf(m.pending) ?? '其他频道'}'
            else if (online)
              data.nameOf(m.channel) ?? '在语音中',
            if (m.textMuted) '文字禁言',
            if (m.voiceMuted) '禁麦',
            ...m.roles,
            if (!online && (m.roles.isEmpty || m.role != 'member')) m.badge,
          ].join(' · ');
    final privileged = !former && !m.blocked && m.role != 'member';
    final owner = m.role == 'owner';
    return Padding(
      key: ValueKey('space-person-${m.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: GestureDetector(
        onSecondaryTapUp: actions
            ? (info) => _contextMenu(m, info.globalPosition, volume)
            : null,
        onLongPressStart: actions
            ? (info) => _contextMenu(m, info.globalPosition, volume)
            : null,
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: volume ? () => _openVolume(m) : null,
          child: Padding(
            padding: EdgeInsets.fromLTRB(4, 5, manages ? 0 : 10, 5),
            child: Row(
              children: [
                _avatar(m, live, online),
                const SizedBox(width: 7),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Tooltip(
                              message: '$name\n$status',
                              triggerMode: actions
                                  ? TooltipTriggerMode.manual
                                  : null,
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: former || m.blocked
                                      ? workspaceSubtle
                                      : privileged
                                      ? (owner
                                            ? const Color(0xffffd492)
                                            : const Color(0xffb6b9ff))
                                      : moonlight,
                                  fontSize: 14,
                                  height: 1.22,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          if (privileged)
                            Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: Tooltip(
                                message: m.badge,
                                child: Icon(
                                  owner
                                      ? Icons.workspace_premium_rounded
                                      : Icons.shield_rounded,
                                  color: owner
                                      ? const Color(0xffffd492)
                                      : const Color(0xffb6b9ff),
                                  size: 13,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Row(
                        children: [
                          if (online) ...[
                            VoicePing(
                              key: ValueKey('space-ping-${m.id}'),
                              rttMs: live?.rttMs,
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: Text(
                              status,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _peopleSub,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (manages)
                  SizedBox(
                    width: MediaQuery.sizeOf(context).width < 740 ? 48 : 28,
                    height: MediaQuery.sizeOf(context).width < 740 ? 48 : 36,
                    child: PopupMenuButton<String>(
                      tooltip: '管理 ${m.name}',
                      enabled: !widget.busy,
                      color: channelBase,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                      onSelected: (v) => _select(m, v),
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        size: MediaQuery.sizeOf(context).width < 740 ? 24 : 17,
                        color: workspaceSubtle,
                      ),
                      itemBuilder: (_) => _menuItems(m, volume),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _section(String label, int count, bool online) => Padding(
    padding: const EdgeInsets.fromLTRB(15, 15, 10, 4),
    child: Row(
      children: [
        if (online) ...[
          const Icon(Icons.graphic_eq_rounded, size: 14, color: voiceGreen),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text(
            '$label  ·  $count',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: online ? voiceGreen : workspaceSubtle,
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _rows(List<SpaceMember> visible) {
    if (visible.isEmpty) {
      return Center(
        child: Text(_query.isEmpty ? '暂无记录' : '没有匹配的成员', style: _peopleSub),
      );
    }
    final grouped = _group == _Group.members;
    final online = grouped
        ? visible.where((m) => m.channel != null).toList()
        : const <SpaceMember>[];
    final others = grouped
        ? visible.where((m) => m.channel == null).toList()
        : visible;
    final call = widget.call;
    final order = <SpaceMember?>[
      if (online.isNotEmpty) ...[null, ...online],
      if (others.isNotEmpty) ...[if (grouped) null, ...others],
    ];
    Widget list(Map<String, RoomMemberView> live) => ListView.builder(
      key: ValueKey(_group),
      padding: const EdgeInsets.only(bottom: 14),
      itemCount: order.length,
      itemBuilder: (_, i) {
        final person = order[i];
        if (person == null) {
          final active = online.isNotEmpty && i == 0;
          return _section(
            active ? '语音中' : '其他成员',
            active ? online.length : others.length,
            active,
          );
        }
        return _person(person, live[person.participant]);
      },
    );
    if (call == null || !online.any((m) => m.participant != null)) {
      return list(const {});
    }
    // One snapshot per update. Never use a nickname, account or local RTT in
    // place of the participant ID for this live session.
    return ListenableBuilder(
      listenable: call,
      builder: (_, _) => list({
        for (final person in call.members) person.participantId: person,
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final members = data.members.where((m) => !m.blocked);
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
          (p) =>
              _query.isEmpty ||
              p.name.toLowerCase().contains(_query) ||
              p.roles.any((role) => role.toLowerCase().contains(_query)) ||
              p.badge.toLowerCase().contains(_query),
        )
        .toList();
    return Material(
      color: _peopleBase,
      child: LayoutBuilder(
        builder: (context, box) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(15, 10, 6, 6),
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
                            fontSize: 14,
                            color: moonlight,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text('累计 ${data.totalMembers} 人来过', style: _peopleSub),
                      ],
                    ),
                  ),
                  if (data.manages)
                    PopupMenuButton<_Group>(
                      tooltip: '成员与来访记录',
                      initialValue: _group,
                      color: channelBase,
                      onSelected: (group) => setState(() => _group = group),
                      icon: const Icon(
                        Icons.manage_history_rounded,
                        size: 20,
                        color: workspaceSubtle,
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
            if (box.maxHeight > 214)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                child: TextFormField(
                  key: const Key('space_member_search'),
                  initialValue: _query,
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                  style: const TextStyle(fontSize: 13, color: moonlight),
                  cursorColor: const Color(0xffb6b9ff),
                  decoration: InputDecoration(
                    hintText: '搜索成员或身份',
                    fillColor: const Color(0xff17181e),
                    filled: true,
                    hintStyle: const TextStyle(
                      fontSize: 12,
                      color: workspaceSubtle,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide.none,
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: const BorderSide(color: linkPurple),
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 9,
                    ),
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      size: 17,
                      color: workspaceSubtle,
                    ),
                    prefixIconConstraints: const BoxConstraints(minWidth: 34),
                  ),
                ),
              ),
            Expanded(child: _rows(visible)),
          ],
        ),
      ),
    );
  }
}
