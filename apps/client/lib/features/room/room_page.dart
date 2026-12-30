import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../dream_ui.dart';
import '../../core/lobby_controller.dart';
import 'space_panel.dart';
import 'channel_chat.dart';
import '../settings/settings_page.dart';

/// 托梦实时语音房间主界面（成员列表、说话高亮、单人音量、网络指标、房主管控、临时聊天与底部语控栏）。
class RoomPage extends StatefulWidget {
  const RoomPage({
    super.key,
    this.lobby,
    required this.controller,
    required this.updateService,
  });

  final VoiceRoomController controller;
  final LobbyController? lobby;
  final TuoMengUpdateService updateService;

  @override
  State<RoomPage> createState() => _RoomPageState();
}

class _RoomPageState extends State<RoomPage> {
  final TextEditingController _chatInputController = TextEditingController();
  final ScrollController _chatScrollController = ScrollController();

  @override
  void dispose() {
    _chatInputController.dispose();
    _chatScrollController.dispose();
    super.dispose();
  }

  Future<void> _copyText(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已复制$label')));
  }

  Future<void> _sendChat() async {
    final text = _chatInputController.text;
    if (text.trim().isEmpty) {
      return;
    }
    final sent = await widget.controller.sendChatMessage(text);
    if (sent && mounted) {
      _chatInputController.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_chatScrollController.hasClients) {
          _chatScrollController.animateTo(
            _chatScrollController.position.minScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          );
        }
      });
    }
  }

  String _phaseLabel(RoomConnectionPhase phase) {
    return switch (phase) {
      RoomConnectionPhase.connected => '已连接',
      RoomConnectionPhase.connecting => '连接中...',
      RoomConnectionPhase.reconnecting => '重连中...',
      RoomConnectionPhase.disconnected => '已断开',
      RoomConnectionPhase.idle => '未连接',
    };
  }

  Color _phaseColor(RoomConnectionPhase phase) {
    return switch (phase) {
      RoomConnectionPhase.connected => dreamMint,
      RoomConnectionPhase.reconnecting ||
      RoomConnectionPhase.connecting => const Color(0xFFFBBF24),
      _ => const Color(0xFFF87171),
    };
  }

  Future<void> _openSettings() async {
    final controller = widget.controller;
    controller.showAudioSettings(true);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          controller: widget.controller,
          updateService: widget.updateService,
        ),
      ),
    );
    controller.showAudioSettings(false);
  }

  ({String delay, String rate, String loss}) _readings(
    VoiceRoomController ctrl,
  ) {
    final metrics = ctrl.networkMetrics;
    final connected = ctrl.connectionPhase == RoomConnectionPhase.connected;
    String sample(double? value, String unit, int precision) {
      if (!connected) return '—';
      if (value == null || !value.isFinite || value < 0) return '采样中';
      return '${value.toStringAsFixed(precision)}$unit';
    }

    return (
      delay: sample(metrics.rttMs, ' ms', 0),
      rate: !connected
          ? '—'
          : !ctrl.isMicActivelyPublishing
          ? '未发送'
          : sample(metrics.sendKbps, ' kbps', 1),
      loss: sample(metrics.packetLossPercent, '%', 1),
    );
  }

  Future<void> _showNetwork() async {
    final ctrl = widget.controller;
    final settings = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('实时通话状态'),
        content: AnimatedBuilder(
          animation: ctrl,
          builder: (_, _) {
            if (!ctrl.isInRoom) return const Text('通话已结束');
            final stats = _readings(ctrl);
            final quality = ctrl.settings.voiceQuality;
            Widget line(String label, String value) => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: const TextStyle(color: starlight),
                    ),
                  ),
                  Text(
                    value,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            );
            return SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  line('网络往返延迟', stats.delay),
                  line('实际发送码率', stats.rate),
                  line('丢包率', stats.loss),
                  const Divider(height: 24, color: nightLine),
                  line('语音音质', quality.label),
                  line('发送上限', '${quality.kbps} kbps'),
                  if (ctrl.voiceQualityError case final error?)
                    Text(error, style: const TextStyle(color: dreamCoral)),
                  const Text(
                    '延迟只计算网络往返时间。实际码率随说话和网络状况变化，静音时不发送语音。',
                    style: TextStyle(
                      fontSize: 13,
                      color: starlight,
                      height: 1.6,
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('调整音质'),
          ),
        ],
      ),
    );
    if (settings == true && mounted && ctrl.isInRoom) await _openSettings();
  }

  Widget _header(VoiceRoomController ctrl, double width, bool short) {
    final session = ctrl.session!;
    final stats = _readings(ctrl);
    final color = _phaseColor(ctrl.connectionPhase);
    final compact = width < 620;
    final invite = ctrl.spaceInviteCode;
    final code = ctrl.isInviteActive ? session.inviteCode : null;
    final link = ctrl.isInviteActive ? session.inviteLink : null;
    final phase = _phaseLabel(ctrl.connectionPhase);
    final summary = [
      if (compact &&
          !short &&
          (width >= 355 ||
              ctrl.connectionPhase != RoomConnectionPhase.connected))
        phase,
      '延迟 ${stats.delay}',
      stats.rate == '未发送' ? '语音未发送' : '发送 ${stats.rate}',
      if (width >= 740) '丢包 ${stats.loss}',
      if (width >= 1000) '仅网络指标，非嘴到耳总延迟',
    ].join('  ·  ');
    final network = Tooltip(
      message: '查看实时通话状态',
      child: InkWell(
        key: const Key('voice_network'),
        onTap: _showNetwork,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.network_check_rounded, size: 16, color: color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: starlight, fontSize: 12),
                ),
              ),
              const Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: starlight,
              ),
            ],
          ),
        ),
      ),
    );
    final heading = Row(
      children: [
        if (!compact) ...[
          Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: dreamMint.withValues(alpha: .09),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const SoundGlyph(size: 23),
          ),
          const SizedBox(width: 14),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (ctrl.isRoomLocked)
                    const Padding(
                      padding: EdgeInsets.only(right: 4),
                      child: Icon(
                        Icons.lock_rounded,
                        size: 16,
                        color: dreamLilac,
                      ),
                    ),
                  Flexible(
                    child: Text(
                      session.roomName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: moonlight,
                        fontWeight: FontWeight.w700,
                        fontSize: compact ? 17 : 20,
                      ),
                    ),
                  ),
                  const SizedBox(width: 9),
                  Tooltip(
                    message: phase,
                    child: Icon(Icons.circle, size: 7, color: color),
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 6),
                    Text(phase, style: TextStyle(fontSize: 12, color: color)),
                  ],
                ],
              ),
              if (!compact || short) network,
            ],
          ),
        ),
        if (invite != null && (!compact || width > 370))
          IconButton(
            tooltip: '复制服务器邀请码',
            onPressed: () => _copyText('服务器邀请码', invite),
            icon: const Icon(Icons.person_add_alt_1_rounded, size: 21),
          ),
        if (ctrl.isHost ||
            code != null ||
            link != null ||
            (invite != null && width <= 370))
          PopupMenuButton<String>(
            tooltip: ctrl.isHost ? '房主管控' : '房间邀请',
            icon: Icon(
              ctrl.isHost
                  ? Icons.admin_panel_settings_outlined
                  : Icons.link_rounded,
            ),
            onSelected: (action) async {
              switch (action) {
                case 'lock':
                  await ctrl.toggleRoomLock();
                case 'rotate':
                  await ctrl.rotateInviteCode();
                case 'revoke':
                  await ctrl.revokeInviteCode();
                case 'space':
                  await _copyText('服务器邀请码', invite!);
                case 'code':
                  await _copyText('邀请码', code!);
                case 'link':
                  await _copyText('邀请链接', link!);
              }
            },
            itemBuilder: (_) => [
              if (invite != null && width <= 370)
                const PopupMenuItem(value: 'space', child: Text('复制服务器邀请码')),
              if (code != null)
                PopupMenuItem(value: 'code', child: Text('复制邀请码 $code')),
              if (link != null)
                const PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
              if (ctrl.isHost) ...[
                PopupMenuItem(
                  value: 'lock',
                  child: Text(ctrl.isRoomLocked ? '解锁房间' : '锁定房间'),
                ),
                if (!ctrl.isSpaceCall) ...[
                  if (!ctrl.isInviteActive)
                    const PopupMenuItem(enabled: false, child: Text('邀请已撤销')),
                  const PopupMenuItem(value: 'rotate', child: Text('更换邀请码')),
                  if (ctrl.isInviteActive)
                    const PopupMenuItem(value: 'revoke', child: Text('撤销邀请')),
                ],
              ],
            ],
          ),
        IconButton(
          tooltip: '语音与设备设置',
          onPressed: _openSettings,
          icon: const Icon(Icons.settings_outlined, size: 21),
        ),
      ],
    );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 24,
        vertical: short
            ? 2
            : compact
            ? 6
            : 12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [heading, if (compact && !short) network],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return AnimatedBuilder(
      animation: ctrl,
      builder: (context, _) {
        if (ctrl.session == null) return const SizedBox.shrink();
        final notice = ctrl.errorMessage ?? ctrl.statusMessage;
        final page = Scaffold(
          backgroundColor: nightBase,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (_, box) {
                final short = box.maxHeight < 365;
                final wide = box.maxWidth >= 740;
                final members = _MembersPane(controller: ctrl);
                final lobby = widget.lobby;
                final space = ctrl.isSpaceCall ? lobby?.activeSpace : null;
                final chat = space != null && lobby != null
                    ? ChannelChat(
                        key: ValueKey((space.id, lobby.activeChannel)),
                        client: space,
                        channel: lobby.activeChannel,
                      )
                    : _ChatPane(
                        controller: ctrl,
                        inputController: _chatInputController,
                        scrollController: _chatScrollController,
                        onSend: _sendChat,
                      );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (box.maxHeight >= 175)
                      _header(ctrl, box.maxWidth, short)
                    else
                      const SizedBox.shrink(),
                    const Divider(height: 1, color: nightLine),
                    if (space != null && lobby != null)
                      Offstage(
                        offstage: box.maxHeight < 340,
                        child: SpaceStrip(
                          key: ValueKey((space.id, lobby.activeChannel)),
                          lobby: lobby,
                          client: space,
                          compact: short,
                        ),
                      ),
                    if (notice != null && !short)
                      Container(
                        color: ctrl.errorMessage != null
                            ? const Color(0xFF362031)
                            : const Color(0xFF142B3F),
                        padding: const EdgeInsets.only(left: 16, right: 6),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                notice,
                                style: const TextStyle(fontSize: 13),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            IconButton(
                              tooltip: '知道了',
                              icon: const Icon(Icons.close_rounded, size: 17),
                              onPressed: ctrl.clearMessages,
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      key: const ValueKey('voice_room_panels'),
                      child: wide
                          ? Row(
                              children: [
                                Expanded(child: members),
                                const VerticalDivider(
                                  width: 1,
                                  color: nightLine,
                                ),
                                SizedBox(
                                  width: (box.maxWidth * .34).clamp(
                                    288.0,
                                    438.0,
                                  ),
                                  child: ColoredBox(
                                    color: const Color(0xFF10192B),
                                    child: chat,
                                  ),
                                ),
                              ],
                            )
                          : DefaultTabController(
                              length: 2,
                              child: Column(
                                children: [
                                  TabBar(
                                    labelColor: dreamMint,
                                    unselectedLabelColor: starlight,
                                    dividerColor: nightLine,
                                    indicatorColor: dreamMint,
                                    labelPadding: const EdgeInsets.symmetric(
                                      horizontal: 2,
                                    ),
                                    tabs: [
                                      Tab(
                                        height: short ? 34 : 46,
                                        text: '房间成员 (${ctrl.members.length})',
                                      ),
                                      Tab(
                                        height: short ? 34 : 46,
                                        text: space == null
                                            ? '临时聊天 (${ctrl.chatMessages.length})'
                                            : '频道聊天',
                                      ),
                                    ],
                                  ),
                                  Expanded(
                                    child: TabBarView(
                                      children: [members, chat],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                    ),
                    if (box.maxHeight >= 235)
                      _VoiceControlDock(
                        controller: ctrl,
                        showHold: box.maxHeight >= 290,
                      ),
                  ],
                );
              },
            ),
          ),
        );
        final lobby = widget.lobby;
        if (lobby == null || !ctrl.isSpaceCall) return page;
        // Tie the notice to this room's lifetime. A disconnect removes it
        // immediately and can never leave a dialog over the next room.
        return ListenableBuilder(
          listenable: lobby,
          child: page,
          builder: (context, child) => Stack(
            fit: StackFit.expand,
            children: [
              child!,
              if (lobby.firstVoiceMuted &&
                  ctrl.connectionPhase == RoomConnectionPhase.connected) ...[
                const ModalBarrier(dismissible: false, color: Color(0xb3070d1c)),
                AlertDialog(
                  key: const Key('first_voice_notice'),
                  scrollable: true,
                  icon: const Icon(Icons.mic_off_rounded, size: 38, color: dreamMint),
                  title: const Text('首次进服，已为你闭麦'),
                  content: Text('你已进入「${lobby.activeSpace?.name ?? '服务器'}」。现在可以听到大家说话，其他人听不到你。准备好后，点下方的麦克风按钮解除静音。'),
                  actions: [
                    FilledButton(
                      onPressed: lobby.acknowledgeFirstVoice,
                      child: const Text('知道了，保持闭麦'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _MembersPane extends StatelessWidget {
  const _MembersPane({required this.controller});
  final VoiceRoomController controller;

  @override
  Widget build(BuildContext context) {
    final members = controller.members;
    return LayoutBuilder(
      builder: (_, box) {
        final padding = box.maxWidth >= 500 ? 22.0 : 14.0;
        final available = box.maxWidth - 2 * padding;
        final columns = ((available + 14) / 246).floor().clamp(1, 4);
        final width = (available - 14 * (columns - 1)) / columns;
        return ListView(
          padding: EdgeInsets.all(padding),
          children: [
            if (MediaQuery.sizeOf(context).width >= 740) ...[
              Row(
                children: [
                  const Text(
                    '房间成员',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: moonlight,
                    ),
                  ),
                  const SizedBox(width: 9),
                  Text(
                    '${members.length}',
                    style: const TextStyle(color: starlight),
                  ),
                ],
              ),
              const SizedBox(height: 15),
            ],
            Wrap(
              spacing: 14,
              runSpacing: 14,
              children: [
                for (final member in members)
                  SizedBox(
                    key: ValueKey(member.participantId),
                    width: width,
                    child: _MemberCard(
                      member: member,
                      showInputMode: controller.supportsPushToTalk,
                      grid: columns > 1,
                      canModerate: controller.isHost && !member.isLocal,
                      volumeControl:
                          member.isLocal &&
                              controller.bridge.platformName != 'windows'
                          ? null
                          : _RoomVolume(controller: controller, member: member),
                      onToggleHostMute: () => controller.setMemberHostMuted(
                        member.participantId,
                        !member.isHostMuted,
                      ),
                      onKick: () => controller.kickMember(member.participantId),
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _MemberCard extends StatelessWidget {
  const _MemberCard({
    required this.member,
    required this.showInputMode,
    required this.grid,
    required this.canModerate,
    required this.volumeControl,
    required this.onToggleHostMute,
    required this.onKick,
  });

  final RoomMemberView member;
  final bool showInputMode;
  final bool grid;
  final bool canModerate;
  final Widget? volumeControl;
  final VoidCallback onToggleHostMute;
  final VoidCallback onKick;

  @override
  Widget build(BuildContext context) {
    final speaking = member.isSpeaking;
    final avatar = DreamAvatar(
      member.nickname,
      size: grid ? 62 : 44,
      speaking: speaking,
    );
    final status = member.isHostMuted
        ? '已被房主禁麦'
        : member.isDeafened
        ? '已闭耳'
        : member.isMuted
        ? '已静音'
        : speaking
        ? '正在说话'
        : '麦克风就绪';
    final meta = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: grid
          ? CrossAxisAlignment.center
          : CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: grid
              ? MainAxisAlignment.center
              : MainAxisAlignment.start,
          children: [
            Flexible(
              child: Text(
                member.nickname,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  color: moonlight,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (member.isHost)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: Tooltip(
                  message: '房主',
                  child: Icon(
                    Icons.workspace_premium_rounded,
                    size: 18,
                    color: Color(0xFFFFCF8E),
                  ),
                ),
              ),
            if (member.isLocal)
              const Padding(
                padding: EdgeInsets.only(left: 6),
                child: Text(
                  '我',
                  style: TextStyle(fontSize: 12, color: dreamLilac),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 5,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: grid ? WrapAlignment.center : WrapAlignment.start,
          children: [
            if (speaking)
              const SoundGlyph(size: 14)
            else
              Icon(
                member.isMuted || member.isHostMuted
                    ? Icons.mic_off_rounded
                    : Icons.mic_none_rounded,
                size: 15,
                color: starlight,
              ),
            Text(
              status,
              style: TextStyle(
                fontSize: 12,
                color: member.isHostMuted
                    ? dreamCoral
                    : speaking
                    ? dreamMint
                    : starlight,
              ),
            ),
            if (showInputMode)
              Text(
                member.inputMode == VoiceInputMode.ptt ? '· 按键说话' : '· 自由麦',
                style: const TextStyle(fontSize: 12, color: starlight),
              ),
          ],
        ),
      ],
    );
    final moderation = PopupMenuButton<String>(
      tooltip: '房主操作',
      icon: const Icon(Icons.more_horiz_rounded, color: starlight, size: 20),
      onSelected: (action) async {
        if (action == 'mute') {
          onToggleHostMute();
        } else if (action == 'kick') {
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('移出房间？'),
              content: Text('移出后，${member.nickname} 将无法再次进入这个房间。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('移出'),
                ),
              ],
            ),
          );
          if (ok == true && context.mounted) onKick();
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'mute',
          child: Text(member.isHostMuted ? '解除服务端禁麦' : '服务端禁止发言'),
        ),
        const PopupMenuItem(
          value: 'kick',
          child: Text('踢出房间并拉黑本房', style: TextStyle(color: dreamCoral)),
        ),
      ],
    );
    return AnimatedContainer(
      duration: Duration(milliseconds: speaking ? 35 : 150),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: speaking
              ? const [Color(0xFF173A40), Color(0xFF122532)]
              : const [Color(0xFF19263F), Color(0xFF121C2F)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: speaking ? dreamMint : nightLine, width: 1.2),
      ),
      child: Stack(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              grid ? 26 : 16,
              16,
              grid ? 12 : 14,
            ),
            child: Column(
              children: [
                if (grid) ...[
                  avatar,
                  const SizedBox(height: 15),
                  meta,
                ] else
                  Row(
                    children: [
                      avatar,
                      const SizedBox(width: 15),
                      Expanded(child: meta),
                      if (canModerate) moderation,
                    ],
                  ),
                if (volumeControl != null) ...[
                  const SizedBox(height: 12),
                  volumeControl!,
                ] else if (grid)
                  SizedBox(
                    height: 48,
                    child: Center(
                      child: SoundGlyph(
                        size: 21,
                        color: member.isMuted ? starlight : dreamMint,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (grid && canModerate)
            Positioned(top: 0, right: 0, child: moderation),
        ],
      ),
    );
  }
}

class _RoomVolume extends StatelessWidget {
  const _RoomVolume({required this.controller, required this.member});
  final VoiceRoomController controller;
  final RoomMemberView member;

  @override
  Widget build(BuildContext context) {
    final local = member.isLocal;
    final percent = local
        ? controller.settings.microphoneGainPercent
        : (member.volume * 100).round();
    final color = percent == 0
        ? dreamCoral
        : local
        ? dreamMint
        : dreamLilac;
    final label = local ? '我的麦克风' : '收听音量';
    final hint = local
        ? '调整队友听到的声音，超过 100% 可能失真'
        : '只调整你听到的${member.nickname}的声音，超过 100% 可能失真';
    final error = local ? controller.microphoneGainError : null;
    void change(double value) {
      if (local) {
        controller.setMicrophoneGainPercent(value.round());
      } else {
        controller.setMemberVolume(member.participantId, value.round() / 100);
      }
    }

    return Container(
      decoration: BoxDecoration(
        color: const Color(0x66091427),
        borderRadius: BorderRadius.circular(12),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 9, right: 2, top: 3),
            child: Row(
              children: [
                Icon(
                  local
                      ? Icons.mic_none_rounded
                      : percent == 0
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                  size: 17,
                  color: color,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Tooltip(
                    message: hint,
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: moonlight),
                    ),
                  ),
                ),
                Tooltip(
                  message: '还原到 100%',
                  child: TextButton(
                    key: ValueKey('volume_reset_${member.participantId}'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      foregroundColor: color,
                    ),
                    onPressed: () => change(100),
                    child: Text('$percent%'),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 36,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                activeTrackColor: color,
                inactiveTrackColor: const Color(0xFF374766),
                thumbColor: moonlight,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              ),
              child: Semantics(
                label: local ? label : '${member.nickname}的$label',
                child: Slider(
                  key: ValueKey('room_volume_${member.participantId}'),
                  value: percent.toDouble(),
                  max: local ? 200 : RoomMemberView.maxListeningVolume * 100,
                  semanticFormatterCallback: (v) => '${v.round()}%',
                  onChanged: change,
                ),
              ),
            ),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 9),
              child: Text(
                error,
                style: const TextStyle(fontSize: 12, color: dreamCoral),
              ),
            ),
        ],
      ),
    );
  }
}

class _ChatPane extends StatelessWidget {
  const _ChatPane({
    required this.controller,
    required this.inputController,
    required this.scrollController,
    required this.onSend,
  });

  final VoiceRoomController controller;
  final TextEditingController inputController;
  final ScrollController scrollController;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final messages = controller.chatMessages;
    return LayoutBuilder(
      builder: (_, box) {
        final full = box.maxHeight > 248;
        final desktop = MediaQuery.sizeOf(context).width >= 740;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (full)
              Padding(
                padding: EdgeInsets.fromLTRB(18, desktop ? 21 : 10, 16, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (desktop)
                      const Text(
                        '临时聊天',
                        style: TextStyle(
                          color: moonlight,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    const Tooltip(
                      message: '最近 100 条消息只保存在内存中，离房后清空。',
                      child: Text(
                        '仅保留最近 100 条，离房清空',
                        style: TextStyle(color: starlight, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: messages.isEmpty
                  ? (full
                        ? const Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.forum_outlined,
                                  size: 34,
                                  color: dreamLilac,
                                ),
                                SizedBox(height: 12),
                                Text(
                                  '发条消息给队友吧',
                                  style: TextStyle(color: starlight),
                                ),
                              ],
                            ),
                          )
                        : const SizedBox.shrink())
                  : ListView.builder(
                      reverse: true,
                      controller: scrollController,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      itemCount: messages.length,
                      itemBuilder: (context, index) {
                        final msg = messages[messages.length - 1 - index];
                        final time = TimeOfDay.fromDateTime(
                          msg.sentAt,
                        ).format(context);
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: Column(
                            crossAxisAlignment: msg.isLocal
                                ? CrossAxisAlignment.end
                                : CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${msg.senderName}   $time',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: starlight,
                                ),
                              ),
                              const SizedBox(height: 5),
                              Container(
                                constraints: BoxConstraints(
                                  maxWidth: box.maxWidth * .78,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 13,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: msg.isLocal
                                      ? const Color(0xFF184340)
                                      : const Color(0xFF23304A),
                                  borderRadius: BorderRadius.circular(14)
                                      .copyWith(
                                        topLeft: Radius.circular(
                                          msg.isLocal ? 14 : 3,
                                        ),
                                        topRight: Radius.circular(
                                          msg.isLocal ? 3 : 14,
                                        ),
                                      ),
                                ),
                                child: Text(
                                  msg.text,
                                  style: const TextStyle(
                                    color: moonlight,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                13,
                full ? 10 : 0,
                13,
                full ? 15 : 4,
              ),
              child: TextField(
                key: const Key('chat_input_field'),
                controller: inputController,
                maxLength: ChatMessage.maxLength,
                textInputAction: TextInputAction.send,
                decoration: InputDecoration(
                  hintText: '发消息给队友',
                  counterText: '',
                  isDense: true,
                  suffixIcon: IconButton(
                    key: const Key('chat_send_button'),
                    tooltip: '发送',
                    onPressed: onSend,
                    icon: const Icon(
                      Icons.send_rounded,
                      size: 20,
                      color: dreamMint,
                    ),
                  ),
                ),
                onSubmitted: (_) => onSend(),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _VoiceControlDock extends StatelessWidget {
  const _VoiceControlDock({required this.controller, required this.showHold});
  final VoiceRoomController controller;
  final bool showHold;

  @override
  Widget build(BuildContext context) {
    final muted = controller.isManualMuted || controller.isHostMuted;
    final deaf = controller.isDeafened;
    final allowPtt = controller.supportsPushToTalk;
    final ptt = allowPtt && controller.inputMode == VoiceInputMode.ptt;
    final active = controller.isMicActivelyPublishing;
    final mic = controller.isHostMuted
        ? '房主禁麦中'
        : controller.isManualMuted
        ? '已手动静音'
        : deaf
        ? '已闭耳'
        : controller.isInterruptedBySystem
        ? '语音中断'
        : controller.bridge.platformName == 'windows' &&
              controller.settings.microphoneGainPercent == 0
        ? '麦克风音量为 0'
        : ptt && !active
        ? '待发言'
        : '麦克风开启';
    final live = controller.isPttTransmitting && active;
    final shortcut = controller.bridge.supportsGlobalPtt
        ? controller.settings.pttKeyBinding.displayName
        : null;
    final held = GestureDetector(
      onTapDown: (_) => controller.setManualPttHeld(true),
      onTapUp: (_) => controller.setManualPttHeld(false),
      onTapCancel: () => controller.setManualPttHeld(false),
      child: Container(
        key: const Key('ptt_hold_button'),
        alignment: Alignment.center,
        height: 43,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: live ? dreamMint : const Color(0xFF283755),
          borderRadius: BorderRadius.circular(13),
        ),
        child: Text(
          live
              ? '正在发话'
              : shortcut != null
              ? '按住 $shortcut 或此处发言'
              : '按住说话',
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: TextStyle(
            color: live ? nightBase : moonlight,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    return LayoutBuilder(
      builder: (_, box) {
        final wide = box.maxWidth >= 740;
        final tiny = box.maxWidth < 460;
        final showRoute = controller.bridge.supportsAudioOutputRouteSwitch;
        Widget control({
          required String key,
          required String text,
          required String tooltip,
          required Color bg,
          required Color fg,
          required IconData icon,
          required VoidCallback? action,
          bool iconOnly = false,
        }) {
          return Tooltip(
            message: tooltip,
            child: FilledButton(
              key: Key(key),
              onPressed: action,
              style: FilledButton.styleFrom(
                backgroundColor: bg,
                foregroundColor: fg,
                disabledForegroundColor: dreamCoral,
                minimumSize: const Size(44, 46),
                padding: EdgeInsets.symmetric(horizontal: iconOnly ? 10 : 14),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 20),
                  if (!iconOnly) ...[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        }

        const dim = Color(0xFF25334C);
        const danger = Color(0xFF502938);
        final microphone = control(
          key: 'mute_toggle_button',
          text: mic,
          tooltip: controller.isHostMuted
              ? mic
              : muted
              ? '取消静音'
              : '静音',
          bg: muted
              ? danger
              : active
              ? dreamMint
              : dim,
          fg: muted
              ? dreamCoral
              : active
              ? nightBase
              : moonlight,
          icon: active ? Icons.mic_rounded : Icons.mic_off_rounded,
          action: controller.isHostMuted ? null : controller.toggleMute,
          iconOnly: box.maxWidth < (showRoute ? 375 : 320),
        );
        return Container(
          decoration: const BoxDecoration(
            color: nightPanel,
            border: Border(top: BorderSide(color: nightLine)),
          ),
          padding: EdgeInsets.symmetric(
            horizontal: wide ? 22 : 10,
            vertical: wide ? 16 : 9,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (wide)
                    SizedBox(width: 148, child: microphone)
                  else
                    Expanded(child: microphone),
                  const SizedBox(width: 8),
                  control(
                    key: 'deafen_toggle_button',
                    text: deaf ? '已闭耳' : '闭耳',
                    tooltip: deaf ? '取消闭耳' : '闭耳',
                    bg: deaf ? danger : dim,
                    fg: deaf ? dreamCoral : moonlight,
                    icon: deaf
                        ? Icons.headset_off_rounded
                        : Icons.headphones_rounded,
                    action: controller.toggleDeafen,
                    iconOnly: tiny,
                  ),
                  if (allowPtt && wide) ...[
                    const SizedBox(width: 20),
                    for (final mode in [VoiceInputMode.vad, VoiceInputMode.ptt])
                      TextButton(
                        onPressed: () => controller.setInputMode(mode),
                        style: TextButton.styleFrom(
                          foregroundColor: controller.inputMode == mode
                              ? dreamMint
                              : starlight,
                          backgroundColor: controller.inputMode == mode
                              ? const Color(0xFF1C3940)
                              : null,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(
                          mode == VoiceInputMode.vad ? '自由麦' : '按键说话',
                        ),
                      ),
                  ] else if (allowPtt)
                    PopupMenuButton<VoiceInputMode>(
                      tooltip: '切换说话模式',
                      initialValue: controller.inputMode,
                      icon: Icon(
                        ptt ? Icons.touch_app_rounded : Icons.tune_rounded,
                        color: ptt ? dreamMint : starlight,
                      ),
                      onSelected: controller.setInputMode,
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: VoiceInputMode.vad,
                          child: Text('自由麦'),
                        ),
                        PopupMenuItem(
                          value: VoiceInputMode.ptt,
                          child: Text('按键说话'),
                        ),
                      ],
                    ),
                  if (showRoute)
                    PopupMenuButton<AudioOutputRoute>(
                      tooltip: '切换音频输出路由',
                      onSelected: controller.selectAudioOutputRoute,
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: AudioOutputRoute.bluetooth,
                          child: Text('蓝牙耳机'),
                        ),
                        PopupMenuItem(
                          value: AudioOutputRoute.speaker,
                          child: Text('扬声器'),
                        ),
                        PopupMenuItem(
                          value: AudioOutputRoute.earpiece,
                          child: Text('听筒'),
                        ),
                      ],
                      icon: const Icon(Icons.speaker_phone_rounded, size: 20),
                    ),
                  if (wide && ptt) ...[
                    const SizedBox(width: 10),
                    Expanded(flex: 3, child: held),
                  ] else if (wide)
                    const Spacer(),
                  const SizedBox(width: 8),
                  control(
                    key: 'leave_room_button',
                    text: '离房',
                    tooltip: '离开语音房',
                    bg: danger,
                    fg: dreamCoral,
                    icon: Icons.call_end_rounded,
                    action: () => controller.leaveRoom(notice: '已离开语音房'),
                    iconOnly: tiny,
                  ),
                ],
              ),
              if (!wide && ptt && showHold) ...[
                const SizedBox(height: 8),
                held,
              ],
            ],
          ),
        );
      },
    );
  }
}
