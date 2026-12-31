part of 'voice_dock.dart';

extension _MobileControls on WorkspaceVoiceDock {
  Widget _phoneDock(BuildContext context, double width, bool short) {
    final small = width < 355;
    final muted = room.isManualMuted || room.isHostMuted || room.isDeafened;
    final deaf = room.isDeafened;
    final route = room.currentOutputRoute;
    final speaker = route == AudioOutputRoute.speaker;
    final locked = room.isHostMuted || deaf || !_ready;
    final reconnecting =
        room.connectionPhase == RoomConnectionPhase.reconnecting;
    final interrupted = room.isInterruptedBySystem || !_ready;
    final recover = room.isInRoom && room.canResumeCallAudio;
    final tiny = short && width < 470;

    Widget action(
      String key,
      String label,
      String tip,
      IconData icon,
      VoidCallback? onTap, {
      Color? tint,
      bool hangUp = false,
    }) {
      final fg = hangUp ? Colors.white : tint ?? moonlight;
      final bg = hangUp
          ? const Color(0xffc93e56)
          : tint?.withValues(alpha: .15) ?? const Color(0xff30323c);
      final glyph = Icon(icon, size: 23, color: fg);
      return Expanded(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: width < 220
                ? 1
                : small
                ? 2
                : 4,
          ),
          child: Tooltip(
            message: tip,
            child: Semantics(
              button: true,
              enabled: onTap != null,
              label: label,
              excludeSemantics: true,
              onTap: onTap,
              child: Opacity(
                opacity: onTap != null || muted && key == 'mute_toggle_button'
                    ? 1
                    : .54,
                child: Material(
                  color: bg,
                  borderRadius: BorderRadius.circular(15),
                  child: InkWell(
                    key: Key(key),
                    borderRadius: BorderRadius.circular(15),
                    onTap: onTap,
                    child: SizedBox(
                      height: short ? 48 : 58,
                      child: tiny
                          ? Center(child: glyph)
                          : Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                glyph,
                                const SizedBox(height: 2),
                                Flexible(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      label,
                                      maxLines: 1,
                                      style: TextStyle(
                                        color: fg,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget status() =>
        _connection(small: true, iconOnly: tiny && !reconnecting);
    Widget channel() =>
        _channel(small: small || short || !compact, iconOnly: tiny);
    Widget settings() => _button(
      tiny ? 36 : 48,
      'workspace_voice_settings',
      '语音设置',
      Icons.settings_outlined,
      room.isBusy ? null : openSettings,
    );
    final mic = action(
      'mute_toggle_button',
      room.isHostMuted
          ? '禁麦中'
          : muted
          ? '已闭麦'
          : interrupted
          ? '已暂停'
          : '开麦中',
      room.isHostMuted
          ? '房主禁麦中'
          : deaf
          ? '先取消闭耳'
          : muted
          ? '取消静音'
          : '静音',
      muted || interrupted ? Icons.mic_off_rounded : Icons.mic_rounded,
      locked ? null : room.toggleMute,
      tint: muted || interrupted ? dreamCoral : dreamMint,
    );
    final hangUp = action(
      'leave_room_button',
      '挂断',
      '离开语音房',
      Icons.call_end_rounded,
      (!reconnecting && !recover && room.isBusy) || !room.isInRoom
          ? null
          : () => room.leaveRoom(notice: '已离开语音房'),
      hangUp: true,
    );
    final controls = Row(
      children: [
        if (short) ...[
          status(),
          SizedBox(
            width: tiny ? 32 : (width * .16).clamp(65, 155),
            child: channel(),
          ),
          if (!tiny || !reconnecting) settings(),
        ],
        mic,
        action(
          'deafen_toggle_button',
          deaf
              ? '已闭耳'
              : interrupted
              ? '已暂停'
              : '收听中',
          deaf ? '取消闭耳' : '闭耳',
          deaf ? Icons.headset_off_rounded : Icons.headphones_rounded,
          _ready ? room.toggleDeafen : null,
          tint: deaf ? dreamCoral : null,
        ),
        action(
          'speaker_toggle_button',
          room.switchingOutput
              ? '切换中'
              : switch (route) {
                  AudioOutputRoute.bluetooth => '蓝牙耳机',
                  AudioOutputRoute.wiredHeadset => '有线耳机',
                  AudioOutputRoute.speaker => '免提开',
                  AudioOutputRoute.earpiece => '免提关',
                  _ => '免提',
                },
          '切换音频输出路由',
          switch (route) {
            AudioOutputRoute.bluetooth => Icons.bluetooth_audio_rounded,
            AudioOutputRoute.wiredHeadset => Icons.headset_rounded,
            AudioOutputRoute.speaker => Icons.volume_up_rounded,
            _ => Icons.phone_in_talk_rounded,
          },
          _ready && !room.switchingOutput && !interrupted
              ? () => _chooseRoute(context)
              : null,
          tint: speaker ? dreamMint : null,
        ),
        hangUp,
      ],
    );
    return Material(
      color: _background,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          small ? 4 : 7,
          short ? 2 : 0,
          small ? 4 : 7,
          short ? 2 : 8,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (recover)
              SizedBox(
                height: 48,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      flex: width < 280 ? 2 : 4,
                      child: _ResumeCallAudio(
                        key: ValueKey((room, room.callGeneration)),
                        room: room,
                      ),
                    ),
                    if (short && width >= 320) mic,
                    if (short) hangUp,
                  ],
                ),
              )
            else if (!short)
              SizedBox(
                height: 48,
                child: Row(
                  children: [
                    if (width >= 300)
                      SizedBox(
                        width: 44,
                        child: Center(child: _identity(iconOnly: true)),
                      ),
                    Expanded(child: channel()),
                    status(),
                    settings(),
                  ],
                ),
              ),
            if (!short || !recover) controls,
          ],
        ),
      ),
    );
  }

  Future<void> _chooseRoute(BuildContext context) async {
    final call = room.callGeneration;
    final current = room.currentOutputRoute;
    final choices = {
      for (final device in room.outputDevices) device.route,
      current,
    };
    final external =
        choices.contains(AudioOutputRoute.bluetooth) ||
        choices.contains(AudioOutputRoute.wiredHeadset);
    AudioOutputRoute? selected;
    if (!external) {
      selected = current == AudioOutputRoute.speaker
          ? AudioOutputRoute.earpiece
          : AudioOutputRoute.speaker;
    } else {
      selected = await showModalBottomSheet<AudioOutputRoute>(
        context: context,
        showDragHandle: true,
        backgroundColor: _background,
        builder: (ctx) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final (route, label, icon) in const [
                (
                  AudioOutputRoute.bluetooth,
                  '蓝牙耳机',
                  Icons.bluetooth_audio_rounded,
                ),
                (AudioOutputRoute.wiredHeadset, '有线耳机', Icons.headset_rounded),
                (
                  AudioOutputRoute.earpiece,
                  '手机听筒',
                  Icons.phone_in_talk_rounded,
                ),
                (AudioOutputRoute.speaker, '免提外放', Icons.volume_up_rounded),
              ])
                if (choices.contains(route) ||
                    route == AudioOutputRoute.speaker)
                  ListTile(
                    title: Text(label),
                    leading: Icon(icon),
                    selected: route == current,
                    textColor: moonlight,
                    iconColor: moonlight,
                    selectedColor: dreamMint,
                    trailing: route == current
                        ? const Icon(Icons.check_rounded)
                        : null,
                    onTap: () => Navigator.pop(ctx, route),
                  ),
            ],
          ),
        ),
      );
    }
    if (selected == null ||
        !context.mounted ||
        !_ready ||
        call != room.callGeneration ||
        selected == room.currentOutputRoute) {
      return;
    }
    await room.selectAudioOutputRoute(selected);
    if (!context.mounted ||
        call != room.callGeneration ||
        !room.isInRoom ||
        room.currentOutputRoute == selected) {
      return;
    }
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('手机没有切换到所选设备，请检查通话输出。')));
  }
}

/// Keep the retry state attached to this call, including while the keyboard
/// opens. Never send mute or route commands to recover Android audio focus.
class _ResumeCallAudio extends StatefulWidget {
  const _ResumeCallAudio({required this.room, required super.key});
  final VoiceRoomController room;

  @override
  State<_ResumeCallAudio> createState() => _ResumeCallAudioState();
}

class _ResumeCallAudioState extends State<_ResumeCallAudio> {
  bool _busy = false, _failed = false;

  Future<void> _request() async {
    final room = widget.room;
    if (_busy || !room.isInRoom || !room.canResumeCallAudio) return;
    final generation = room.callGeneration;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var accepted = false;
    try {
      accepted = await room.resumeCallAudio();
    } catch (_) {
      // A missing native channel should leave the user able to retry.
    }
    if (!mounted || generation != room.callGeneration || !room.isInRoom) return;
    setState(() {
      _busy = false;
      _failed = !accepted;
    });
  }

  @override
  Widget build(BuildContext context) {
    final hint = _failed ? '请先暂停其他应用，再重试' : '声音被其他应用打断，仍在频道';
    final label = _busy ? '恢复中' : '恢复声音';
    final onTap = _busy ? null : _request;
    final description = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        hint,
        maxLines: 1,
        style: const TextStyle(
          color: _waiting,
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
    final action = FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            _busy ? Icons.sync_rounded : Icons.volume_up_rounded,
            color: moonlight,
            size: 18,
          ),
          const SizedBox(width: 4),
          Text(
            label,
            maxLines: 1,
            style: const TextStyle(
              color: moonlight,
              fontSize: 14,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
    return Semantics(
      button: true,
      liveRegion: true,
      enabled: !_busy,
      label: '$hint。$label',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: const Color(0xff403425),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          key: const Key('resume_call_audio_button'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: LayoutBuilder(
              builder: (_, box) {
                if (box.maxWidth < 265) {
                  return Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(child: description),
                      Flexible(child: action),
                    ],
                  );
                }
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(flex: 2, child: description),
                    const SizedBox(width: 8),
                    Flexible(child: action),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
