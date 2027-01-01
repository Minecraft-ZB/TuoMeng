import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../core/room_controller.dart';
import '../core/models.dart';

/// Synchronize the optional, separate OS tool window only when its contents
/// change. No chat, server identifier, audio or secret is sent to the window.
class WindowsGameTools {
  WindowsGameTools(this.room, {this.onDucking}) {
    _channel.setMethodCallHandler(_action);
    room.addListener(sync);
    sync();
  }
  final VoiceRoomController room;
  final VoidCallback? onDucking;
  bool _checkedDucking = false;
  static const _channel = MethodChannel('tuomeng/call_tools');
  static final issue = ValueNotifier<String?>(null);
  static bool recordingKey = false;
  (bool, bool, String, int)? _sent;
  var _disposed = false;

  static String caption(VoiceRoomController room) {
    if (!room.isInRoom || !room.settings.gameHud) return '';
    final mic = room.isHostMuted
        ? '已禁麦'
        : room.isManualMuted
        ? '已闭麦'
        : room.isMicActivelyPublishing
        ? '开麦中'
        : '麦克风暂停';
    final state = room.isDeafened ? '已闭耳' : '收听中';
    final talkers = room.members
        .where(
          (m) => m.isSpeaking && !m.isMuted && !m.isHostMuted && !m.isDeafened,
        )
        .take(3)
        .map((m) => m.nickname.replaceAll(RegExp(r'[\r\n\t]'), ' '));
    return [
      room.connectionPhase == RoomConnectionPhase.connected
          ? '托梦  ·  $mic  ·  $state'
          : '托梦  ·  连接中',
      if (talkers.isEmpty) '当前无人说话' else ...talkers.map((name) => '•  $name'),
    ].join('\n');
  }

  void sync() {
    if (_disposed) return;
    if (!_checkedDucking &&
        onDucking != null &&
        room.isInRoom &&
        room.connectionPhase == RoomConnectionPhase.connected) {
      _checkedDucking = true;
      unawaited(_checkDucking());
    }
    final settings = room.settings;
    final keys =
        room.isInRoom &&
        settings.callHotkeys &&
        room.connectionPhase == RoomConnectionPhase.connected;
    final data = (
      keys,
      settings.gameHudPassthrough,
      caption(room),
      room.callGeneration,
    );
    if (data == _sent) return;
    _sent = data;
    unawaited(_send(data));
  }

  Future<void> _checkDucking() async {
    try {
      final enabled = await _channel.invokeMethod<bool>('ducking');
      if (!_disposed && room.isInRoom && enabled == true) onDucking?.call();
    } on Exception {
      // Previous runners do not expose the Windows communication preference.
    }
  }

  Future<void> _send((bool, bool, String, int) data) async {
    String? reason;
    try {
      final results = await _channel.invokeMapMethod<String, bool>('update', {
        'keys': data.$1,
        'through': data.$2,
        'label': data.$3,
      });
      if (data.$1 && results?['keys'] != true) {
        reason = '快捷键已被占用。请关闭冲突的快捷键后重新开启。';
      } else if (data.$3.isNotEmpty && results?['overlay'] != true) {
        reason = '迷你语音窗没有打开，请重新开启。';
      }
    } on Exception {
      if (data.$1 || data.$3.isNotEmpty) reason = '当前客户端不支持游戏快捷工具，请更新托梦。';
    }
    if (!_disposed && _sent == data) issue.value = reason;
  }

  Future<void> _action(MethodCall call) async {
    if (_disposed ||
        call.method != 'action' ||
        !room.isInRoom ||
        room.isBusy ||
        room.connectionPhase != RoomConnectionPhase.connected ||
        !room.settings.callHotkeys ||
        recordingKey ||
        _sent?.$4 != room.callGeneration) {
      return;
    }
    switch (call.arguments) {
      case 0:
        if (!room.isHostMuted && !room.isDeafened) await room.toggleMute();
      case 1:
        await room.toggleDeafen();
      case 2:
        await room.setGameTools(hud: !room.settings.gameHud);
      case 3:
        await room.leaveRoom(notice: '已通过快捷键退出语音');
    }
  }

  void dispose() {
    _disposed = true;
    room.removeListener(sync);
    _channel.setMethodCallHandler(null);
    unawaited(_send((false, true, '', 0)));
  }
}
