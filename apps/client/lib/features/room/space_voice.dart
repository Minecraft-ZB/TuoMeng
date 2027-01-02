import 'dart:async';
import 'package:flutter/material.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';
import 'latency.dart';
import 'space_shared.dart';
import 'member_actions.dart';
import 'voice_avatar.dart';
import 'share_controls.dart';

/// Voice rooms never create a chat widget or start a message poll.
class VoiceStage extends StatelessWidget {
  const VoiceStage({
    super.key,
    required this.client,
    this.actions,
    required this.data,
    required this.channel,
    required this.room,
    required this.current,
    required this.switching,
    required this.join,
  });

  final SpaceClient client;
  final SpaceMemberActions? actions;
  final SpaceDetail data;
  final VoiceChannel channel;
  final VoiceRoomController? room;
  final bool current, switching;
  final VoidCallback? join;

  @override
  Widget build(BuildContext context) {
    final call = room;
    if (call == null) return _content(context, const []);
    return ListenableBuilder(
      listenable: call,
      builder: (context, _) => _content(context, call.members),
    );
  }

  Widget _content(BuildContext context, List<RoomMemberView> live) {
    final preview = data.members
        .where((m) => !m.blocked && m.channel == channel.id)
        .toList();
    final count = current ? live.length : preview.length;
    final reconnecting =
        room?.connectionPhase == RoomConnectionPhase.reconnecting;
    final showCount = current || count > 0 ? count : channel.people;
    return ColoredBox(
      color: const Color(0xff191a21),
      child: LayoutBuilder(
        builder: (_, box) {
          final short = box.maxHeight < 210;
          final inset = box.maxWidth < 480 ? 12.0 : 22.0;
          return Column(
            children: [
              if (!short && count > 0)
                Padding(
                  padding: EdgeInsets.fromLTRB(inset, 8, inset, 6),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.headphones_rounded,
                        color: dreamMint,
                        size: 18,
                      ),
                      const SizedBox(width: 7),
                      Text(
                        reconnecting ? '正在重连' : '$showCount 人在语音',
                        style: const TextStyle(
                          color: moonlight,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (current && room?.screenShare != null) ...[
                        const SizedBox(width: 8),
                        Expanded(child: ShareStageActions(room!)),
                      ] else if (current && live.any((m) => !m.isLocal)) ...[
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Text(
                            '点队友调整音量',
                            textAlign: TextAlign.right,
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                            style: TextStyle(
                              color: workspaceSubtle,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              Expanded(
                child: count == 0
                    ? _empty(showCount, reconnecting)
                    : LayoutBuilder(
                        builder: (_, area) {
                          final width = area.maxWidth - 2 * inset;
                          final gap = count > 6 && area.maxHeight < 340
                              ? 5.0
                              : count > 6 || area.maxHeight < 350
                              ? 7.0
                              : 10.0;
                          final columns = count == 1 || width < 276
                              ? 1
                              : count > 6 &&
                                    width >= 620 &&
                                    area.maxHeight < 300
                              ? 4
                              : width < 590 || count == 2 || count == 4
                              ? 2
                              : width < 810 || count == 3
                              ? 3
                              : 4;
                          final rows = (count / columns).ceil();
                          final itemWidth = ((width + gap) / columns - gap)
                              .clamp(80.0, columns == 1 ? 440.0 : 340.0);
                          final bottom = area.maxHeight < 340 ? 4.0 : 16.0;
                          final available = (area.maxHeight - bottom - 4).clamp(
                            0.0,
                            double.infinity,
                          );
                          final itemHeight = ((available + gap) / rows - gap)
                              .clamp(54.0, itemWidth < 200 ? 172.0 : 212.0);
                          final nameSize = MediaQuery.textScalerOf(
                            context,
                          ).scale(15);
                          final height =
                              itemHeight + (nameSize - 15).clamp(0, 40);
                          return SingleChildScrollView(
                            key: const Key('voice_members'),
                            padding: EdgeInsets.fromLTRB(
                              inset,
                              4,
                              inset,
                              bottom,
                            ),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                minHeight: available,
                                minWidth: width.clamp(0.0, double.infinity),
                              ),
                              child: Center(
                                child: Wrap(
                                  alignment: WrapAlignment.center,
                                  spacing: gap,
                                  runSpacing: gap,
                                  children: [
                                    for (int i = 0; i < count; i++)
                                      SizedBox(
                                        width: itemWidth,
                                        height: height,
                                        child: _tile(
                                          context,
                                          current ? live[i] : null,
                                          current ? null : preview[i],
                                          itemHeight,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (!current && box.maxHeight >= 64)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    inset,
                    short ? 2 : 12,
                    inset,
                    short ? 4 : 18,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 412),
                    child: FilledButton.icon(
                      key: const Key('space_voice_join'),
                      onPressed: join,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(52),
                        backgroundColor: dreamMint,
                        foregroundColor: const Color(0xff103631),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      icon: const Icon(Icons.headphones_rounded, size: 23),
                      label: Text(
                        switching ? '切换语音' : '加入语音',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _empty(int count, bool reconnecting) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircleAvatar(
            radius: 38,
            backgroundColor: spaceAccent,
            child: Icon(Icons.graphic_eq_rounded, size: 42, color: dreamMint),
          ),
          const SizedBox(height: 18),
          Text(
            reconnecting
                ? '正在重连'
                : current
                ? '正在同步成员'
                : count == 0
                ? '还没有人加入'
                : '$count 人在语音',
            style: const TextStyle(
              color: moonlight,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            current
                ? '正在连接语音频道'
                : count == 0
                ? '加入语音，等朋友来聊聊吧'
                : '加入语音后可调整收听音量',
            style: const TextStyle(fontSize: 14, color: workspaceSubtle),
          ),
        ],
      ),
    ),
  );

  Widget _tile(
    BuildContext context,
    RoomMemberView? m,
    SpaceMember? preview,
    double height,
  ) {
    final profile =
        preview ??
        data.members
            .where(
              (p) =>
                  !p.blocked &&
                  (m!.isLocal
                      ? p.id == data.self
                      : p.participant == m.participantId),
            )
            .firstOrNull;
    final name = profile?.name ?? m!.nickname;
    final label = m?.isLocal == true ? '$name（我）' : name;
    final photo = client.portrait(profile);
    final deaf = m?.isDeafened == true || profile?.deafened==true;
    final locked = m?.isHostMuted ?? profile?.voiceMuted ?? false;
    final muted = locked || m?.isMuted == true;
    final speaking = m?.isSpeaking == true && !deaf && !muted;
    final state = deaf
        ? '已闭耳'
        : locked
        ? '已被禁麦'
        : muted
        ? '已闭麦'
        : speaking
        ? '正在说话'
        : '开麦中';
    final compact = height < 106;
    final size = compact
        ? (height * .56).clamp(30.0, 44.0)
        : (height * .41).clamp(40.0, 82.0);
    final avatar = VoiceAvatar(
      name,
      photo: photo,
      size: size,
      speaking: speaking,
      device: m?.deviceKind ?? profile?.deviceKind,
    );
    final title = Tooltip(
      message: label,
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: speaking ? dreamMint : memberNameColor(profile),
          fontSize: 15,
          height: 1.3,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    final share = room?.screenShare;
    final info = Row(
      children: [
        if (m != null || locked)
          Tooltip(
            message: state,
            child: Icon(
              deaf
                  ? Icons.headset_off_rounded
                  : muted
                  ? Icons.mic_off_rounded
                  : speaking
                  ? Icons.graphic_eq_rounded
                  : Icons.mic_rounded,
              color: deaf || muted
                  ? dreamCoral
                  : speaking
                  ? dreamMint
                  : workspaceSubtle,
              size: compact ? 16 : 18,
            ),
          ),
        if (m != null && share != null && !compact)
          ListenableBuilder(
            listenable: share,
            builder: (_, child) {
              final live = m.isLocal
                  ? share.sharing
                  : share.streams.any((s) => s.identity == m.participantId);
              return live
                  ? const Padding(
                      padding: EdgeInsets.only(left: 5),
                      child: Tooltip(
                        message: '正在共享屏幕',
                        child: Icon(Icons.screen_share_rounded, size: 17, color: dreamLilac),
                      ),
                    )
                  : const SizedBox.shrink();
            },
          ),
        if (!compact) const Spacer() else const SizedBox(width: 4),
        if (m != null)
          Flexible(
            flex: 2,
            child: Align(
              alignment: compact ? Alignment.centerLeft : Alignment.centerRight,
              child: VoicePing(rttMs: m.rttMs),
            ),
          ),
      ],
    );
    final canAdjust =
        m != null && (!m.isLocal || room!.bridge.platformName == 'windows');
    void adjust() {
      if (canAdjust) {
        unawaited(showVoiceVolume(context, room!, m, name: name, photo: photo));
      }
    }

    return Material(
      key: ValueKey('voice_card_${m?.participantId ?? preview!.id}'),
      color: speaking ? const Color(0xff1e3a37) : const Color(0xff292b36),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: speaking ? voiceGreen : const Color(0xff343640),
          width: speaking ? 2 : 1,
        ),
      ),
      animationDuration: const Duration(milliseconds: 35),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: canAdjust ? adjust : null,
        onSecondaryTapUp:(details){
          if(actions!=null && profile!=null && m?.isLocal!=true) {
            unawaited(actions!.openMenu(profile,details.globalPosition,canAdjust));
          } else if(canAdjust) { adjust(); }
        },
        child: compact
            ? Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    avatar,
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          title,
                          if (m != null || locked) ...[
                            const SizedBox(height: 4),
                            info,
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              )
            : Stack(
                children: [
                  Positioned(top: 7, left: 9, right: 9, child: info),
                  Padding(
                    padding: EdgeInsets.fromLTRB(10, m == null ? 6 : 24, 10, 5),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: avatar,
                            ),
                          ),
                          SizedBox(height: height < 122 ? 6 : 11),
                          title,
                        ],
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
