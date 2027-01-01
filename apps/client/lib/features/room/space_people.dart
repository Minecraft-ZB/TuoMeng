import 'package:flutter/material.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'latency.dart';
import 'member_actions.dart';

const _peopleBase = Color(0xff202128);
const _peopleSub = TextStyle(
  fontSize: 11.5,
  color: workspaceSubtle,
  height: 1.25,
);

class SpacePeople extends StatefulWidget {
  const SpacePeople({
    super.key,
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
  State<SpacePeople> createState() => _SpacePeopleState();
}

enum _Group { members, former, blocked }

class _SpacePeopleState extends State<SpacePeople> {
  String _query = '';
  _Group _group = _Group.members;
  SpaceDetail get data => widget.data;

  @override
  void didUpdateWidget(SpacePeople oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!data.manages) _group = _Group.members;
  }

  SpaceMemberActions get _actions=>SpaceMemberActions(context,widget.client,data,widget.call,widget.onAction,former:_group==_Group.former);
  final _filter=TextEditingController();
  @override void dispose(){_filter.dispose(); super.dispose();}

  Widget _avatar(SpaceMember person, RoomMemberView? live, bool online) {
    final deaf = live?.isDeafened == true || person.deafened;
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
          child: DreamAvatar(
            person.name,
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
    final manages = data.mayManage(m);
    final device=live?.deviceKind??m.deviceKind;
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
            if(m.deafened) '强制闭耳',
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
            ? (info) => _actions.openMenu(m, info.globalPosition, volume)
            : null,
        onLongPressStart: actions
            ? (info) => _actions.openMenu(m, info.globalPosition, volume)
            : null,
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: volume ? () => _actions.openVolume(m) : () => _actions.profile(m),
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
                              triggerMode: actions && MediaQuery.sizeOf(context).width<740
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
                          if (online && device!=null)
                            Padding(padding:const EdgeInsets.only(left:5),child:Tooltip(
                              message:device=='mobile'?'手机端':'电脑端',
                              child:Icon(device=='mobile'?Icons.smartphone_rounded:Icons.desktop_windows_rounded,size:13,color:device=='mobile'?dreamMint:dreamLilac))),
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
                      onSelected: (v) => _actions.select(m, v),
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        size: MediaQuery.sizeOf(context).width < 740 ? 24 : 17,
                        color: workspaceSubtle,
                      ),
                      itemBuilder: (_) => _actions.items(m, volume),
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
                  controller:_filter,
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                  style: const TextStyle(fontSize: 13, color: moonlight),
                  cursorColor: const Color(0xffb6b9ff),
                  decoration: InputDecoration(
                    hintText: '搜索成员或身份',
                    suffixIcon:_query.isEmpty?null:IconButton(tooltip:'清空搜索',icon:const Icon(Icons.close_rounded,size:18),
                      onPressed:(){_filter.clear();setState(()=>_query='');}),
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
