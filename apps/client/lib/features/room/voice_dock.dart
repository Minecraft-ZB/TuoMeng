import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/member_latency.dart';
import '../../core/models.dart';
import '../../core/portraits.dart';
import '../../core/room_controller.dart';
import '../../platform/platform_bridge.dart';
import '../dream_ui.dart';
import '../settings/game_settings.dart';
import 'share_controls.dart';

part 'mobile_voice_controls.dart';

const _background = channelBase;
const _secondary = Color(0xFFA5A8B2);
const _connected = Color(0xFF43D694);
const _waiting = Color(0xFFF1BE67);
const _radius = BorderRadius.all(Radius.circular(7));

class CompactChatVoiceBar extends InheritedWidget {
  const CompactChatVoiceBar({super.key,required this.active,required super.child});
  final bool active;
  @override bool updateShouldNotify(CompactChatVoiceBar old)=>active!=old.active;
}

/// Pinned to the current call, even when the user browses another channel.
class WorkspaceVoiceDock extends StatelessWidget {
  const WorkspaceVoiceDock({
    super.key,
    required this.room,
    required this.serverName,
    required this.channelName,
    required this.openSettings,
    required this.openNetwork,
    required this.openVoice,
    required this.compact,
    this.photo,
    this.displayName,
    this.editProfile,
    this.accountMenu,
  });

  final VoiceRoomController room;
  final String serverName, channelName;
  final String? displayName;
  final Portrait? photo;
  final VoidCallback? editProfile;
  final Widget Function(Widget)? accountMenu;
  final VoidCallback openSettings, openNetwork, openVoice;
  final bool compact;

  bool get _windows => room.bridge.platformName == 'windows';
  bool get _ready =>
      room.isInRoom &&
      !room.isBusy &&
      room.connectionPhase == RoomConnectionPhase.connected;
  bool get _ptt =>
      room.supportsPushToTalk && room.inputMode == VoiceInputMode.ptt;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: room,
    builder: (context, _) => LayoutBuilder(
      builder: (context, box) {
        final media = MediaQuery.of(context);
        final short =
            compact &&
            (box.maxHeight < 84 ||
                media.size.height <= 360 ||
                media.size.height - media.viewInsets.bottom < 240);
        final width = box.maxWidth;
        if (room.bridge.supportsAudioOutputRouteSwitch && !_windows) {
          final landscape =
              media.size.height < 440 && media.size.width > media.size.height;
          final chatting = context.dependOnInheritedWidgetOfExactType<CompactChatVoiceBar>()?.active == true;
          if ((chatting || media.viewInsets.bottom > 80) && !short && !landscape &&
              !room.canResumeCallAudio && _ready) {
            return _compactPhoneDock(context, width);
          }
          return _phoneDock(
            context,
            width,
            short || landscape || box.maxHeight < 116,
          );
        }
        return Material(
          color: _background,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: short ? 4 : 8,
              vertical: short
                  ? 2
                  : compact
                  ? 3
                  : 5,
            ),
            child: short
                ? _singleRow(width)
                : compact
                ? _mobile(width)
                : _desktop(),
          ),
        );
      },
    ),
  );

  Widget _desktop() => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [_connection(), _channel()],
            ),
          ),
          ShareDockButton(room, size: 36),
          _leave(36),
        ],
      ),
      if (_windows) ...[
        _gain(),
        VoiceMeter(room,small:true),
      ],
      if (_ptt) _pttButton(),
      const Divider(height: 7, thickness: 1, color: Color(0xFF28292F)),
      SizedBox(
        height: 42,
        child: Row(
          children: [
            Expanded(child: _identity()),
            ..._controls(30),
          ],
        ),
      ),
    ],
  );

  Widget _mobile(double width) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        height: 36,
        child: Row(
          children: [
            _connection(small: width < (_windows ? 480 : 380)),
            const SizedBox(width: 12),
            Expanded(child: _channel(small: width < 420)),
            if (_windows)
              SizedBox(
                width: width < 380 ? 100 : 138,
                child: _gain(small: true),
              ),
            if (width >= 350) ShareDockButton(room, size: 38),
            _leave(38),
          ],
        ),
      ),
      SizedBox(
        height: 42,
        child: Row(
          children: [
            Expanded(child: _identity()),
            if (_ptt) SizedBox(width: width > 450 ? 132 : 67, child: _pttButton()),
            ..._controls(width < 340 ? 38 : 42),
          ],
        ),
      ),
    ],
  );

  // Leave room for the composer when a landscape keyboard is visible.
  Widget _singleRow(double width) {
    final narrow = width < 460;
    final size = width < 355 ? 30.0 : 36.0;
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          _connection(small: true, iconOnly: width < (_windows ? 380 : 340)),
          if (width > 420) const SizedBox(width: 12),
          if (narrow && _windows)
            SizedBox(width: size, child: _channel(iconOnly: true))
          else
            Expanded(child: _channel(small: true)),
          if (_windows)
            Flexible(child: _gain(small: true, hideValue: width < 380)),
          if (narrow)
            SizedBox(width: size, child: _identity(iconOnly: true))
          else
            SizedBox(width: 90, child: _identity()),
          if (width >= 420) ShareDockButton(room, size: size),
          ..._controls(size),
          _leave(size),
        ],
      ),
    );
  }

  Widget _connection({bool small = false, bool iconOnly = false}) {
    final (label, color) = switch (room.connectionPhase) {
      RoomConnectionPhase.connected => ('语音已连接', _connected),
      RoomConnectionPhase.connecting => ('正在连接', _waiting),
      RoomConnectionPhase.reconnecting => ('正在重连', _waiting),
      RoomConnectionPhase.disconnected => ('已断开', dreamCoral),
      RoomConnectionPhase.idle => ('未连接', _secondary),
    };
    final metrics = room.networkMetrics;
    final ms = metrics.rttMs;
    final age = metrics.updatedAt?.difference(DateTime.now()).abs();
    final delay =
        ms == null ||
            !ms.isFinite ||
            ms <= 0 ||
            ms > 60000 ||
            (age != null && age >= MemberLatency.lifetime)
        ? '采样中'
        : '${ms.ceil()} ms';
    final reading = room.connectionPhase != RoomConnectionPhase.connected
        ? label
        : small
        ? delay
        : '$label  ·  $delay';
    return Tooltip(
      message: '查看实时通话状态',
      child: InkWell(
        key: const Key('voice_network'),
        onTap: openNetwork,
        borderRadius: _radius,
        child: SizedBox(
          height: room.bridge.supportsAudioOutputRouteSwitch
              ? 48
              : compact
              ? 36
              : 25,
          width: iconOnly
              ? 30
              : compact
              ? (small ? 74 : 136)
              : null,
          child: Row(
            mainAxisAlignment: iconOnly
                ? MainAxisAlignment.center
                : MainAxisAlignment.start,
            children: [
              Icon(
                Icons.signal_cellular_alt_rounded,
                size: 19,
                color: color,
                semanticLabel: iconOnly ? '$label，$reading' : null,
              ),
              if (!iconOnly) ...[
                const SizedBox(width: 4),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      reading,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _channel({bool small = false, bool iconOnly = false}) => Tooltip(
    message: '返回语音频道 · $serverName / $channelName',
    child: InkWell(
      key: const Key('workspace_voice_channel'),
      borderRadius: _radius,
      onTap: room.isBusy ? null : openVoice,
      child: SizedBox(
        height: room.bridge.supportsAudioOutputRouteSwitch
            ? 48
            : compact
            ? 36
            : 23,
        child: Row(
          mainAxisAlignment: iconOnly
              ? MainAxisAlignment.center
              : MainAxisAlignment.start,
          children: [
            Icon(
              Icons.volume_up_rounded,
              color: _secondary,
              size: iconOnly ? 19 : 16,
            ),
            if (!iconOnly) ...[
              const SizedBox(width: 4),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    text: channelName,
                    children: [
                      if (!small && serverName.isNotEmpty)
                        TextSpan(
                          text: '  /  $serverName',
                          style: const TextStyle(color: _secondary),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: moonlight),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  Widget _gain({bool small = false, bool hideValue = false}) {
    final percent = room.settings.microphoneGainPercent;
    final id = room.session?.participantId ?? 'self';
    final error = room.microphoneGainError;
    final color = error != null || percent == 0 ? dreamCoral : dreamMint;
    return SizedBox(
      height: 30,
      child: Row(
        children: [
          if (!small)
            Tooltip(
              message: error ?? '我的麦克风 · 超过 100% 可能失真',
              child: Icon(
                error == null
                    ? Icons.mic_none_rounded
                    : Icons.error_outline_rounded,
                size: 17,
                color: error == null ? _secondary : dreamCoral,
              ),
            ),
          Expanded(
            child: SliderTheme(
              data: const SliderThemeData(
                trackHeight: 3,
                activeTrackColor: dreamMint,
                inactiveTrackColor: Color(0xFF41434D),
                thumbColor: dreamMint,
                thumbShape: RoundSliderThumbShape(enabledThumbRadius: 5),
                overlayShape: RoundSliderOverlayShape(overlayRadius: 11),
              ),
              child: Semantics(
                label: '我的麦克风',
                child: Slider(
                  key: ValueKey('room_volume_$id'),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  value: percent.toDouble(),
                  max: 200,
                  semanticFormatterCallback: (v) => '${v.round()}%',
                  onChanged: _ready
                      ? (v) => room.setMicrophoneGainPercent(v.round())
                      : null,
                ),
              ),
            ),
          ),
          if (!hideValue)
            Tooltip(
              message: error ?? '还原到 100%',
              child: InkWell(
                key: ValueKey('volume_reset_$id'),
                onTap: _ready ? () => room.setMicrophoneGainPercent(100) : null,
                borderRadius: _radius,
                child: SizedBox(
                  width: small ? 33 : 38,
                  height: 28,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '$percent%',
                      style: TextStyle(
                        color: color,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _identity({bool iconOnly = false}) {
    final name =
        displayName ?? room.session?.nickname ?? room.settings.nickname;
    final active = _ready && room.isMicActivelyPublishing;
    final live = active && room.isPttTransmitting;
    final zero = _windows && room.settings.microphoneGainPercent == 0;
    final blocked =
        !_ready ||
        room.isHostMuted ||
        room.isManualMuted ||
        room.isDeafened ||
        room.isInterruptedBySystem ||
        zero;
    final status = room.isHostMuted
        ? '房主禁麦中'
        : room.isManualMuted
        ? '已手动静音'
        : room.isDeafened
        ? '已闭耳'
        : room.isInterruptedBySystem
        ? '语音中断'
        : !_ready
        ? '麦克风暂停'
        : zero
        ? '音量为 0'
        : _ptt
        ? (live ? '正在发话' : '按住说话')
        : active
        ? '自由麦'
        : '麦克风暂停';
    final content = Row(
      mainAxisAlignment: iconOnly
          ? MainAxisAlignment.center
          : MainAxisAlignment.start,
      children: [
        _avatar(name, active, iconOnly),
        if (!iconOnly) ...[
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: moonlight,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      status,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11,
                        color: blocked
                            ? dreamCoral
                            : _ptt
                            ? dreamMint
                            : _secondary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
    return Tooltip(message: '$name · $status', child: content);
  }

  Widget _avatar(String name, bool active, bool small) {
    final avatar = DreamAvatar(
      name, photo: photo, size: small ? 23 : 27,
      speaking: active && (room.members.firstOrNull?.isSpeaking ?? false),
    );
    return accountMenu?.call(avatar) ?? InkWell(
      onTap: editProfile,
      borderRadius: BorderRadius.circular(24),
      child: avatar,
    );
  }

  Widget _pttButton() {
    final key = room.settings.pttKeyBinding.displayName;
    final enabled = _ready && !room.isHostMuted && !room.isManualMuted &&
        !room.isDeafened && !room.isInterruptedBySystem &&
        (!_windows || room.settings.microphoneGainPercent > 0);
    return _HoldToSpeak(
      room: room, enabled: enabled, live: room.isPttTransmitting,
      child: Container(
        height: 32, alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: _radius,
          color: (enabled ? dreamMint : _secondary).withValues(alpha: .1),
        ),
        child: FittedBox(fit: BoxFit.scaleDown, child: Text(
          compact ? '按住 $key' : '按住 $key 或此处发言',
          style: TextStyle(color: enabled ? dreamMint : _secondary, fontSize: 12, fontWeight: FontWeight.w600),
        )),
      ),
    );
  }

  Widget _devices({required bool input}) => PopupMenuButton<Object>(
    key: Key(input ? 'dock_inputs' : 'dock_outputs'),
    tooltip: input ? '切换说话模式' : '切换输出设备',
    enabled: _ready,
    onSelected: (value) {
      if (!_ready) return;
      if (value is VoiceInputMode) {
        if (!room.isHostMuted) unawaited(room.setInputMode(value));
      } else if (value is String) {
        unawaited(input ? room.selectInputDevice(value) : room.selectOutputDevice(value));
      }
    },
    itemBuilder: (_) {
      final devices = input ? room.inputDevices : room.outputDevices;
      final selected = input ? room.settings.selectedInputDeviceId : room.settings.selectedOutputDeviceId;
      return [
        if (input && room.supportsPushToTalk) ...[
          for (final mode in VoiceInputMode.values)
            CheckedPopupMenuItem<Object>(value: mode, enabled: !room.isHostMuted, checked: room.inputMode == mode,
                child: Text(mode == VoiceInputMode.vad ? '自由麦' : '按键说话')),
          const PopupMenuDivider(),
        ],
        PopupMenuItem<Object>(enabled: false, child: Text(input ? '麦克风' : '声音输出')),
        CheckedPopupMenuItem<Object>(value: '', checked: selected == null || selected == 'default' || selected.isEmpty,
            child: const Text('跟随系统')),
        for (final d in devices)
          if (d.id.isNotEmpty && d.id != 'default')
            CheckedPopupMenuItem<Object>(value: d.id, checked: selected == d.id,
                child: Text(d.label, maxLines:2, overflow: TextOverflow.ellipsis)),
      ];
    },
    child: SizedBox(
      width: 18, height: 30,
      child: Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: input && _ptt ? dreamMint : _secondary),
    ),
  );

  List<Widget> _controls(double size) {
    final muted = room.isManualMuted || room.isHostMuted;
    final deaf = room.isDeafened;
    final enabled = _ready;
    return [
      _button(
        size,
        'mute_toggle_button',
        room.isHostMuted
            ? '房主禁麦中'
            : deaf
            ? '先取消闭耳'
            : muted
            ? '取消静音'
            : '静音',
        muted || deaf ? Icons.mic_off_rounded : Icons.mic_rounded,
        enabled && !room.isHostMuted && !deaf ? room.toggleMute : null,
        danger: muted || deaf,
      ),
      if (_windows || room.supportsPushToTalk) _devices(input:true),
      _button(
        size,
        'deafen_toggle_button',
        deaf ? '取消闭耳' : '闭耳',
        deaf ? Icons.headset_off_rounded : Icons.headphones_rounded,
        enabled ? room.toggleDeafen : null,
        danger: deaf,
      ),
      if (_windows) _devices(input:false),
      _button(
        size,
        'workspace_voice_settings',
        '语音设置',
        Icons.settings_outlined,
        room.isBusy ? null : openSettings,
      ),
    ];
  }

  Widget _leave(double size) => _button(
    size,
    'leave_room_button',
    '离开语音房',
    Icons.call_end_rounded,
    !room.isInRoom || (room.isBusy && room.connectionPhase != RoomConnectionPhase.connecting && room.connectionPhase != RoomConnectionPhase.reconnecting)
        ? null
        : () => room.leaveRoom(notice: '已离开语音房'),
    danger: true,
  );

  Widget _button(
    double size,
    String key,
    String label,
    IconData icon,
    VoidCallback? action, {
    bool danger = false,
  }) => Tooltip(
    message: label,
    child: SizedBox.square(
      dimension: size,
      child: IconButton(
        key: Key(key),
        onPressed: action,
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: const RoundedRectangleBorder(borderRadius: _radius),
          backgroundColor: danger
              ? dreamCoral.withValues(alpha: .09)
              : Colors.transparent,
          foregroundColor: danger ? dreamCoral : moonlight,
          disabledForegroundColor: danger
              ? dreamCoral
              : _secondary.withValues(alpha: .55),
        ),
        icon: Icon(icon, size: 19),
      ),
    ),
  );
}

/// Keep the pointer paired with its original room when resizing the workspace.
class _HoldToSpeak extends StatefulWidget {
  const _HoldToSpeak({
    required this.room,
    required this.enabled,
    required this.live,
    required this.child,
  });

  final VoiceRoomController room;
  final bool enabled, live;
  final Widget child;

  @override
  State<_HoldToSpeak> createState() => _HoldToSpeakState();
}

class _HoldToSpeakState extends State<_HoldToSpeak> {
  int? _pointer;
  int? _generation;

  void _release(VoiceRoomController room) {
    if (_pointer == null) return;
    _pointer = null;
    // Resizing or revoking permission can unmount this control mid-press.
    // Releasing synchronously from dispose would notify a locked widget tree.
    final generation = _generation;
    scheduleMicrotask(() {
      if (room.isInRoom && room.callGeneration == generation) {
        unawaited(room.setManualPttHeld(false));
      }
    });
  }

  @override
  void didUpdateWidget(_HoldToSpeak oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled || oldWidget.room != widget.room) {
      _release(oldWidget.room);
    }
  }

  @override
  void dispose() {
    _release(widget.room);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final key = widget.room.settings.pttKeyBinding.displayName;
    return Tooltip(
      message: widget.room.bridge.supportsGlobalPtt ? '按住 $key 或此处发言' : '按住说话',
      child: Listener(
        key: const Key('ptt_hold_button'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (!widget.enabled || _pointer != null || event.buttons & 1 == 0) {
            return;
          }
          _pointer = event.pointer;
          _generation = widget.room.callGeneration;
          unawaited(widget.room.setManualPttHeld(true));
        },
        onPointerUp: (event) {
          if (event.pointer == _pointer) _release(widget.room);
        },
        onPointerCancel: (event) {
          if (event.pointer == _pointer) _release(widget.room);
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: widget.live ? dreamMint.withValues(alpha: .10) : null,
            borderRadius: _radius,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
