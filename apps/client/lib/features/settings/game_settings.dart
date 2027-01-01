import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/room_controller.dart';
import '../../platform/platform_bridge.dart';
import '../../platform/windows_game_tools.dart';
import '../dream_ui.dart';

/// Only keys explicitly pressed in the focused recorder are considered.
int? bindingFor(LogicalKeyboardKey key) {
  final label = key.keyLabel.toUpperCase();
  if (RegExp(r'^[A-Z0-9]$').hasMatch(label)) return label.codeUnitAt(0);
  if (RegExp(r'^F([1-9]|1[0-9]|2[0-4])$').hasMatch(label)) {
    return 0x6f + int.parse(label.substring(1));
  }
  return {
    LogicalKeyboardKey.tab: 9,
    LogicalKeyboardKey.space: 32,
    LogicalKeyboardKey.capsLock: 20,
    LogicalKeyboardKey.shiftLeft: 0xa0,
    LogicalKeyboardKey.shiftRight: 0xa1,
    LogicalKeyboardKey.controlLeft: 0xa2,
    LogicalKeyboardKey.controlRight: 0xa3,
    LogicalKeyboardKey.altLeft: 0xa4,
    LogicalKeyboardKey.altRight: 0xa5,
    LogicalKeyboardKey.backquote: 0xc0,
    LogicalKeyboardKey.arrowLeft: 0x25,
    LogicalKeyboardKey.arrowUp: 0x26,
    LogicalKeyboardKey.arrowRight: 0x27,
    LogicalKeyboardKey.arrowDown: 0x28,
    LogicalKeyboardKey.insert: 0x2d,
    LogicalKeyboardKey.home: 0x24,
    LogicalKeyboardKey.end: 0x23,
    LogicalKeyboardKey.pageUp: 0x21,
    LogicalKeyboardKey.pageDown: 0x22,
    LogicalKeyboardKey.semicolon: 0xba,
    LogicalKeyboardKey.equal: 0xbb,
    LogicalKeyboardKey.comma: 0xbc,
    LogicalKeyboardKey.minus: 0xbd,
    LogicalKeyboardKey.period: 0xbe,
    LogicalKeyboardKey.slash: 0xbf,
    LogicalKeyboardKey.bracketLeft: 0xdb,
    LogicalKeyboardKey.backslash: 0xdc,
    LogicalKeyboardKey.bracketRight: 0xdd,
    LogicalKeyboardKey.quoteSingle: 0xde,
    LogicalKeyboardKey.numpad0: 0x60,
    LogicalKeyboardKey.numpad1: 0x61,
    LogicalKeyboardKey.numpad2: 0x62,
    LogicalKeyboardKey.numpad3: 0x63,
    LogicalKeyboardKey.numpad4: 0x64,
    LogicalKeyboardKey.numpad5: 0x65,
    LogicalKeyboardKey.numpad6: 0x66,
    LogicalKeyboardKey.numpad7: 0x67,
    LogicalKeyboardKey.numpad8: 0x68,
    LogicalKeyboardKey.numpad9: 0x69,
  }[key];
}

Future<void> recordTalkKey(
  BuildContext context,
  VoiceRoomController room,
) async {
  if (WindowsGameTools.recordingKey) return;
  WindowsGameTools.recordingKey = true;
  try {
    final value = await showDialog<PttKeyBinding>(
      context: context,
      builder: (_) => const _KeyRecorder(),
    );
    if (context.mounted && value != null) await room.setPttBinding(value);
  } finally {
    WindowsGameTools.recordingKey = false;
  }
}

class _KeyRecorder extends StatefulWidget {
  const _KeyRecorder();
  @override
  State<_KeyRecorder> createState() => _KeyRecorderState();
}

class _KeyRecorderState extends State<_KeyRecorder> {
  PttKeyBinding? _candidate;
  bool _unsupported = false;
  int? _pointer;
  void _choose(int? code) => setState(() {
    final keys = HardwareKeyboard.instance;
    final modifiers =
        (keys.isControlPressed && code != 0xa2 && code != 0xa3
            ? PttKeyBinding.ctrl
            : 0) |
        (keys.isShiftPressed && code != 0xa0 && code != 0xa1
            ? PttKeyBinding.shift
            : 0) |
        (keys.isAltPressed && code != 0xa4 && code != 0xa5
            ? PttKeyBinding.alt
            : 0);
    final candidate = code == null
        ? null
        : PttKeyBinding.fromVirtualKeyCode(code, modifiers: modifiers);
    _unsupported = candidate == null || candidate.conflictsWithCallShortcut;
    _candidate = _unsupported ? null : candidate;
  });
  void _submit(int? code) {
    if (code != null &&
        code == _candidate?.virtualKeyCode &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, _candidate);
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    onKeyEvent: (_, e) {
      if (e.logicalKey == LogicalKeyboardKey.escape) {
        return KeyEventResult.ignored;
      }
      final id = bindingFor(e.logicalKey);
      if (e is KeyDownEvent) _choose(id);
      if (e is KeyUpEvent) _submit(id);
      return KeyEventResult.handled;
    },
    child: Listener(
      onPointerDown: (e) {
        final key = switch (e.buttons) {
          kBackMouseButton => 5,
          kForwardMouseButton => 6,
          kMiddleMouseButton => 4,
          _ => null,
        };
        if (key != null) {
          _pointer = e.pointer;
          _choose(key);
        }
      },
      onPointerUp: (e) {
        if (e.pointer == _pointer) _submit(_candidate?.virtualKeyCode);
      },
      child: AlertDialog(
        title: const Text('设置说话键'),
        content: Text(
          _unsupported
              ? '此按键不支持或与通话快捷键冲突，请换一个键。'
              : _candidate == null
              ? '按下说话键或点鼠标侧键、中键。可以搭配 Ctrl、Shift 或 Alt。松开后保存，Esc 取消。'
              : '松开以保存 ${_candidate!.displayName}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
        ],
      ),
    ),
  );
}

class VoiceMeter extends StatelessWidget {
  const VoiceMeter(this.room, {super.key, this.small = false});
  final VoiceRoomController room;
  final bool small;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: room.microphoneLevel,
    builder: (_, level, _) {
      final db = level > 0 ? 20 * math.log(level) / math.ln10 : -60.0;
      final value = ((db + 60) / 60).clamp(0, 1).toDouble();
      return LinearProgressIndicator(
        key: Key(small ? 'dock_meter' : 'settings_meter'),
        value: value,
        semanticsLabel: '麦克风输入电平',
        minHeight: small ? 3 : 7,
        color: value > .95
            ? dreamCoral
            : value > .81
            ? const Color(0xfff9c86b)
            : dreamMint,
        backgroundColor: workspaceLine,
        borderRadius: BorderRadius.circular(4),
      );
    },
  );
}

class GameSettings extends StatelessWidget {
  const GameSettings(this.room, {super.key});
  final VoiceRoomController room;
  @override
  Widget build(BuildContext context) {
    final prefs = room.settings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('迷你语音窗'),
          subtitle: const Text('通话时置顶显示麦克风、耳机和正在说话的队友。适合窗口化和无边框游戏。'),
          value: prefs.gameHud,
          onChanged: (v) => room.setGameTools(hud: v),
        ),
        if (prefs.gameHud)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('允许鼠标穿透'),
            subtitle: const Text('关闭后可拖动小窗调整位置。'),
            value: prefs.gameHudPassthrough,
            onChanged: (v) => room.setGameTools(passthrough: v),
          ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('通话中启用全局快捷键'),
          subtitle: const Text(
            '按住 Ctrl 和 Shift，再按 M 开关麦克风、D 开关耳机、O 切换小窗、L 退出语音。',
          ),
          value: prefs.callHotkeys,
          onChanged: (v) => room.setGameTools(hotkeys: v),
        ),
        ValueListenableBuilder<String?>(
          valueListenable: WindowsGameTools.issue,
          builder: (_, issue, _) => issue == null
              ? const SizedBox.shrink()
              : Text(issue, style: const TextStyle(color: dreamCoral)),
        ),
        const Text(
          '游戏以管理员权限运行时，按键可能无效。请用普通权限启动游戏，或回托梦按住说话。',
          style: TextStyle(fontSize: 12, height: 1.55, color: starlight),
        ),
      ],
    );
  }
}

class SettingRange extends StatefulWidget {
  const SettingRange({
    super.key,
    required this.label,
    required this.current,
    required this.onEnd,
    this.duration = false,
  });
  final String label;
  final int current;
  final ValueChanged<int> onEnd;
  final bool duration;
  @override
  State<SettingRange> createState() => _SettingRangeState();
}

class _SettingRangeState extends State<SettingRange> {
  int? _drag;
  @override
  Widget build(BuildContext context) {
    final value = _drag ?? widget.current;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Text(
          '${widget.label}  $value${widget.duration ? ' 毫秒' : '%'}',
          style: const TextStyle(fontSize: 13, color: starlight),
        ),
        Slider(
          value: value.toDouble(),
          max: widget.duration ? 1000 : 100,
          divisions: 100,
          onChanged: (v) => setState(() => _drag = v.round()),
          onChangeEnd: (v) {
            setState(() => _drag = null);
            widget.onEnd(v.round());
          },
        ),
      ],
    );
  }
}
