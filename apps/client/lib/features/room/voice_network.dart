import 'package:flutter/material.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../dream_ui.dart';

/// Shared diagnostics for both the persistent workspace and legacy rooms.
({String delay, String rate, String loss}) voiceNetworkReadings(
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
    delay: sample(
      metrics.rttMs != null && metrics.rttMs!.isFinite && metrics.rttMs! > 0
          ? metrics.rttMs!.ceilToDouble()
          : null,
      ' ms',
      0,
    ),
    rate: !connected
        ? '—'
        : !ctrl.isMicActivelyPublishing
        ? '未发送'
        : sample(metrics.sendKbps, ' kbps', 1),
    loss: sample(metrics.packetLossPercent, '%', 1),
  );
}

Future<void> showVoiceNetwork(
  BuildContext context,
  VoiceRoomController ctrl,
  Future<void> Function() openSettings,
) async {
  final settings = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Text('实时通话状态'),
      content: AnimatedBuilder(
        animation: ctrl,
        builder: (_, _) {
          if (!ctrl.isInRoom) return const Text('通话已结束');
          final stats = voiceNetworkReadings(ctrl);
          final quality = ctrl.settings.voiceQuality;
          Widget line(String label, String value) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(label, style: const TextStyle(color: starlight)),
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
                  '延迟只计算网络往返时间，不含收音和播放。实际发送量会随声音、网络和防丢包的额外数据变化。',
                  style: TextStyle(fontSize: 13, color: starlight, height: 1.6),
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
  if (settings == true && context.mounted && ctrl.isInRoom) {
    await openSettings();
  }
}
