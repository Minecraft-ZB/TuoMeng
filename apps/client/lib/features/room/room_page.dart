import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../settings/settings_page.dart';

/// 托梦实时语音房间主界面（成员列表、说话高亮、单人音量、网络指标、房主管控、临时聊天与底部语控栏）。
class RoomPage extends StatefulWidget {
  const RoomPage({
    super.key,
    required this.controller,
    required this.updateService,
  });

  final VoiceRoomController controller;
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
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制$label：$value')),
    );
  }

  Future<void> _sendChat() async {
    final text = _chatInputController.text;
    if (text.trim().isEmpty) {
      return;
    }
    final sent = await widget.controller.sendChatMessage(text);
    if (sent) {
      _chatInputController.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_chatScrollController.hasClients) {
          _chatScrollController.animateTo(
            _chatScrollController.position.maxScrollExtent,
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
      RoomConnectionPhase.connected => const Color(0xFF34D399),
      RoomConnectionPhase.reconnecting ||
      RoomConnectionPhase.connecting =>
        const Color(0xFFFBBF24),
      _ => const Color(0xFFF87171),
    };
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(
        <Listenable>[widget.controller, widget.updateService],
      ),
      builder: (context, _) {
        final ctrl = widget.controller;
        final session = ctrl.session;
        if (session == null) {
          return const SizedBox.shrink();
        }
        final metrics = ctrl.networkMetrics;
        final rttText =
            metrics.rttMs != null ? '${metrics.rttMs!.round()} ms' : '--';
        final lossText = metrics.packetLossPercent != null
            ? '${metrics.packetLossPercent!.toStringAsFixed(1)}%'
            : '--';

        return Scaffold(
          appBar: AppBar(
            titleSpacing: 12,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        session.roomName,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: _phaseColor(ctrl.connectionPhase)
                            .withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        _phaseLabel(ctrl.connectionPhase),
                        style: TextStyle(
                          fontSize: 11,
                          color: _phaseColor(ctrl.connectionPhase),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (ctrl.isRoomLocked) ...<Widget>[
                      const SizedBox(width: 6),
                      const Icon(
                        Icons.lock,
                        size: 16,
                        color: Color(0xFFFBBF24),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Tooltip(
                  message:
                      '此数值来自 WebRTC 传输统计，仅反映网络链路延迟与丢包，不等同实际“嘴到耳”总延迟。',
                  child: Text(
                    '网络延迟 RTT $rttText · 丢包 $lossText（仅网络指标，非嘴到耳总延迟）',
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF94A3B8),
                    ),
                  ),
                ),
              ],
            ),
            actions: <Widget>[
              if (ctrl.spaceInviteCode != null)
                IconButton(
                  tooltip: '复制服务器邀请码',
                  onPressed: () => _copyText('服务器邀请码', ctrl.spaceInviteCode!),
                  icon: const Icon(Icons.person_add_alt_1_rounded),
                ),
              if (session.inviteCode != null && ctrl.isInviteActive)
                IconButton(
                  tooltip: '复制邀请码 (${session.inviteCode})',
                  onPressed: () => _copyText('邀请码', session.inviteCode!),
                  icon: const Icon(Icons.key),
                ),
              if (session.inviteLink != null && ctrl.isInviteActive)
                IconButton(
                  tooltip: '复制邀请链接',
                  onPressed: () => _copyText('邀请链接', session.inviteLink!),
                  icon: const Icon(Icons.share),
                ),
              IconButton(
                tooltip: '语音与设备设置',
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SettingsPage(
                        controller: ctrl,
                        updateService: widget.updateService,
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.settings_outlined),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: FilledButton.tonalIcon(
                  key: const Key('leave_room_button'),
                  style: FilledButton.styleFrom(
                    backgroundColor:
                        const Color(0xFFEF4444).withValues(alpha: 0.2),
                    foregroundColor: const Color(0xFFFCA5A5),
                  ),
                  onPressed: () => ctrl.leaveRoom(notice: '已离开语音房'),
                  icon: const Icon(Icons.call_end, size: 18),
                  label: const Text('离房'),
                ),
              ),
            ],
          ),
          body: Column(
            children: <Widget>[
              if (ctrl.errorMessage != null || ctrl.statusMessage != null)
                MaterialBanner(
                  backgroundColor: ctrl.errorMessage != null
                      ? const Color(0xFFEF4444).withValues(alpha: 0.14)
                      : const Color(0xFF0EA5E9).withValues(alpha: 0.14),
                  content: Text(ctrl.errorMessage ?? ctrl.statusMessage ?? ''),
                  actions: <Widget>[
                    TextButton(
                      onPressed: ctrl.clearMessages,
                      child: const Text('知道了'),
                    ),
                  ],
                ),
              if (ctrl.isHost) _HostToolbar(controller: ctrl, onCopy: _copyText),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 820) {
                      return Row(
                        children: <Widget>[
                          Expanded(
                            flex: 3,
                            child: _MembersPane(controller: ctrl),
                          ),
                          const VerticalDivider(width: 1),
                          Expanded(
                            flex: 2,
                            child: _ChatPane(
                              controller: ctrl,
                              inputController: _chatInputController,
                              scrollController: _chatScrollController,
                              onSend: _sendChat,
                            ),
                          ),
                        ],
                      );
                    }
                    return DefaultTabController(
                      length: 2,
                      child: Column(
                        children: <Widget>[
                          TabBar(
                            tabs: <Widget>[
                              Tab(text: '房间成员 (${ctrl.members.length})'),
                              Tab(
                                text:
                                    '临时聊天 (${ctrl.chatMessages.length})',
                              ),
                            ],
                          ),
                          Expanded(
                            child: TabBarView(
                              children: <Widget>[
                                _MembersPane(controller: ctrl),
                                _ChatPane(
                                  controller: ctrl,
                                  inputController: _chatInputController,
                                  scrollController: _chatScrollController,
                                  onSend: _sendChat,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              _VoiceControlDock(controller: ctrl),
            ],
          ),
        );
      },
    );
  }
}

class _HostToolbar extends StatelessWidget {
  const _HostToolbar({
    required this.controller,
    required this.onCopy,
  });

  final VoiceRoomController controller;
  final Future<void> Function(String label, String value) onCopy;

  @override
  Widget build(BuildContext context) {
    final session = controller.session!;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.03),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          const Chip(
            avatar: Icon(Icons.shield_outlined, size: 15),
            label: Text('房主管控', style: TextStyle(fontSize: 12)),
            visualDensity: VisualDensity.compact,
          ),
          if (session.inviteCode != null && controller.isInviteActive)
            ActionChip(
              avatar: const Icon(Icons.copy, size: 15),
              label: Text(
                '邀请码 ${session.inviteCode}',
                style: const TextStyle(fontSize: 12),
              ),
              onPressed: () => onCopy('邀请码', session.inviteCode!),
            )
          else if (!controller.isSpaceCall)
            const Text(
              '邀请已撤销（点击换码可重新开放）',
              style: TextStyle(fontSize: 12, color: Color(0xFFFBBF24)),
            ),
          if (session.inviteLink != null && controller.isInviteActive)
            OutlinedButton.icon(
              onPressed: () => onCopy('邀请链接', session.inviteLink!),
              icon: const Icon(Icons.link, size: 15),
              label: const Text('复制邀请链接'),
            ),
          OutlinedButton.icon(
            onPressed: controller.toggleRoomLock,
            icon: Icon(
              controller.isRoomLocked ? Icons.lock_open : Icons.lock_outline,
              size: 15,
            ),
            label: Text(controller.isRoomLocked ? '解锁房间' : '锁定房间'),
          ),
          if (!controller.isSpaceCall)
            OutlinedButton.icon(
              onPressed: controller.rotateInviteCode,
              icon: const Icon(Icons.autorenew, size: 15),
              label: const Text('更换邀请码'),
            ),
          if (controller.isInviteActive)
            OutlinedButton.icon(
              onPressed: controller.revokeInviteCode,
              icon: const Icon(Icons.block, size: 15),
              label: const Text('撤销邀请'),
            ),
        ],
      ),
    );
  }
}

class _MembersPane extends StatelessWidget {
  const _MembersPane({required this.controller});

  final VoiceRoomController controller;

  @override
  Widget build(BuildContext context) {
    final members = controller.members;
    return ListView.separated(
      padding: const EdgeInsets.all(14),
      itemCount: members.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        if (index == members.length) {
          return const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text(
              '注：单人独立音量调节受 flutter_webrtc 原生接口跨端限制，当前稳定支持 0%～100% 范围（不支持跨端超 100% 增益）。',
              style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
            ),
          );
        }
        final member = members[index];
        return _MemberCard(
          member: member,
          canModerate: controller.isHost && !member.isLocal,
          onVolumeChanged: (v) =>
              controller.setMemberVolume(member.participantId, v),
          onToggleHostMute: () => controller.setMemberHostMuted(
            member.participantId,
            !member.isHostMuted,
          ),
          onKick: () => controller.kickMember(member.participantId),
        );
      },
    );
  }
}

class _MemberCard extends StatelessWidget {
  const _MemberCard({
    required this.member,
    required this.canModerate,
    required this.onVolumeChanged,
    required this.onToggleHostMute,
    required this.onKick,
  });

  final RoomMemberView member;
  final bool canModerate;
  final ValueChanged<double> onVolumeChanged;
  final VoidCallback onToggleHostMute;
  final VoidCallback onKick;

  @override
  Widget build(BuildContext context) {
    final speakingColor =
        member.isSpeaking ? const Color(0xFF10B981) : Colors.transparent;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: member.isSpeaking
              ? const Color(0xFF34D399)
              : Colors.white.withValues(alpha: 0.08),
          width: member.isSpeaking ? 2 : 1,
        ),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: speakingColor, width: 2.5),
                ),
                child: CircleAvatar(
                  radius: 19,
                  backgroundColor: member.isSpeaking
                      ? const Color(0xFF065F46)
                      : const Color(0xFF334155),
                  child: Text(
                    member.nickname.isNotEmpty
                        ? member.nickname.characters.first
                        : '?',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          member.nickname,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (member.isHost)
                          const _MiniTag(
                            text: '房主',
                            color: Color(0xFFF59E0B),
                          ),
                        if (member.isLocal)
                          const _MiniTag(
                            text: '我',
                            color: Color(0xFF38BDF8),
                          ),
                        if (member.isSpeaking)
                          const _MiniTag(
                            text: '正在说话',
                            color: Color(0xFF10B981),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        if (member.isHostMuted)
                          const Text(
                            '已被房主禁麦',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFFF87171),
                            ),
                          )
                        else if (member.isDeafened)
                          const Text(
                            '已闭耳',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFFF87171),
                            ),
                          )
                        else if (member.isMuted)
                          const Text(
                            '已静音',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF94A3B8),
                            ),
                          )
                        else
                          const Text(
                            '麦克风就绪',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF34D399),
                            ),
                          ),
                        Text(
                          member.inputMode == VoiceInputMode.ptt
                              ? '· 按键说话'
                              : '· 自由麦',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (canModerate)
                PopupMenuButton<String>(
                  tooltip: '房主操作',
                  onSelected: (value) {
                    if (value == 'mute') {
                      onToggleHostMute();
                    } else if (value == 'kick') {
                      onKick();
                    }
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'mute',
                      child: Text(
                        member.isHostMuted ? '解除服务端禁麦' : '服务端禁止发言',
                      ),
                    ),
                    const PopupMenuItem<String>(
                      value: 'kick',
                      child: Text(
                        '踢出房间并拉黑本房',
                        style: TextStyle(color: Color(0xFFF87171)),
                      ),
                    ),
                  ],
                ),
            ],
          ),
          if (!member.isLocal) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                const Icon(Icons.volume_up, size: 16, color: Color(0xFF94A3B8)),
                const SizedBox(width: 6),
                Expanded(
                  child: Slider(
                    value: member.volume,
                    min: 0.0,
                    max: 1.0,
                    divisions: 20,
                    label: '${(member.volume * 100).round()}%',
                    onChanged: onVolumeChanged,
                  ),
                ),
                SizedBox(
                  width: 42,
                  child: Text(
                    '${(member.volume * 100).round()}%',
                    textAlign: TextAlign.right,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
        ),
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
    return Column(
      children: <Widget>[
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          color: Colors.white.withValues(alpha: 0.02),
          child: const Text(
            '临时房间文字（仅内存保留最近 100 条，服务端与本地均不落盘）',
            style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
          ),
        ),
        Expanded(
          child: messages.isEmpty
              ? const Center(
                  child: Text(
                    '发条文字给队友报点或发房间号吧',
                    style: TextStyle(color: Color(0xFF64748B)),
                  ),
                )
              : ListView.builder(
                  controller: scrollController,
                  padding: const EdgeInsets.all(12),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final msg = messages[index];
                    return Align(
                      alignment: msg.isLocal
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        constraints: const BoxConstraints(maxWidth: 320),
                        decoration: BoxDecoration(
                          color: msg.isLocal
                              ? const Color(0xFF065F46)
                              : const Color(0xFF1E293B),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              msg.senderName,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Color(0xFF94A3B8),
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(msg.text),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('chat_input_field'),
                  controller: inputController,
                  maxLength: ChatMessage.maxLength,
                  decoration: const InputDecoration(
                    hintText: '输入临时文字消息（≤500字）',
                    counterText: '',
                    isDense: true,
                  ),
                  onSubmitted: (_) => onSend(),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                key: const Key('chat_send_button'),
                onPressed: onSend,
                icon: const Icon(Icons.send, size: 18),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _VoiceControlDock extends StatelessWidget {
  const _VoiceControlDock({required this.controller});

  final VoiceRoomController controller;

  @override
  Widget build(BuildContext context) {
    final isMuted = controller.isManualMuted || controller.isHostMuted;
    final isDeafened = controller.isDeafened;
    final isPtt = controller.inputMode == VoiceInputMode.ptt;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.1)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  key: const Key('mute_toggle_button'),
                  style: FilledButton.styleFrom(
                    backgroundColor: isMuted
                        ? const Color(0xFFDC2626)
                        : const Color(0xFF059669),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: controller.isHostMuted ? null : controller.toggleMute,
                  icon: Icon(isMuted ? Icons.mic_off : Icons.mic),
                  label: Text(
                    controller.isHostMuted
                        ? '房主禁麦中'
                        : (controller.isManualMuted ? '已手动静音' : '麦克风开启'),
                  ),
                ),
                FilledButton.tonalIcon(
                  key: const Key('deafen_toggle_button'),
                  style: FilledButton.styleFrom(
                    backgroundColor: isDeafened
                        ? const Color(0xFFDC2626).withValues(alpha: 0.25)
                        : null,
                    foregroundColor:
                        isDeafened ? const Color(0xFFFCA5A5) : null,
                  ),
                  onPressed: controller.toggleDeafen,
                  icon: Icon(
                    isDeafened ? Icons.headset_off : Icons.headphones,
                  ),
                  label: Text(isDeafened ? '已闭耳' : '闭耳'),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                ChoiceChip(
                  label: const Text('自由麦'),
                  selected: !isPtt,
                  onSelected: (_) =>
                      controller.setInputMode(VoiceInputMode.vad),
                ),
                ChoiceChip(
                  label: const Text('按键说话'),
                  selected: isPtt,
                  onSelected: (_) =>
                      controller.setInputMode(VoiceInputMode.ptt),
                ),
                if (isPtt)
                  GestureDetector(
                    onTapDown: (_) => controller.setManualPttHeld(true),
                    onTapUp: (_) => controller.setManualPttHeld(false),
                    onTapCancel: () => controller.setManualPttHeld(false),
                    child: Container(
                      key: const Key('ptt_hold_button'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: controller.isPttTransmitting
                            ? const Color(0xFF10B981)
                            : const Color(0xFF334155),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        controller.bridge.supportsGlobalPtt
                            ? (controller.isPttTransmitting
                                ? '正在发话（${controller.settings.pttKeyBinding.displayName}）'
                                : '按住 ${controller.settings.pttKeyBinding.displayName} 或按住此处')
                            : (controller.isPttTransmitting
                                ? '正在发话...'
                                : '按住说话'),
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                if (controller.bridge.supportsAudioOutputRouteSwitch)
                  PopupMenuButton<AudioOutputRoute>(
                    tooltip: '切换音频输出路由',
                    onSelected: controller.selectAudioOutputRoute,
                    itemBuilder: (_) => const <PopupMenuEntry<AudioOutputRoute>>[
                      PopupMenuItem<AudioOutputRoute>(
                        value: AudioOutputRoute.bluetooth,
                        child: Text('蓝牙耳机'),
                      ),
                      PopupMenuItem<AudioOutputRoute>(
                        value: AudioOutputRoute.speaker,
                        child: Text('扬声器'),
                      ),
                      PopupMenuItem<AudioOutputRoute>(
                        value: AudioOutputRoute.earpiece,
                        child: Text('听筒'),
                      ),
                    ],
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: Icon(Icons.speaker_phone),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
