import 'package:flutter/material.dart';

import '../../core/models.dart';
import '../../core/portraits.dart';
import '../../core/room_controller.dart';
import '../dream_ui.dart';

const _missingPing = '暂时没有延迟数据，灰色不代表掉线。互看延迟需要双方都使用托梦 0.3.1 或更新版本。';

/// Room-only RTT, never a guess based on a different listener's connection.
class VoicePing extends StatelessWidget {
  const VoicePing({super.key, required this.rttMs});
  final double? rttMs;

  @override
  Widget build(BuildContext context) {
    final sample = rttMs;
    final ms = sample != null && sample.isFinite && sample > 0
        ? sample.ceil()
        : null;
    final bars = ms == null
        ? 0
        : ms < 100
        ? 3
        : ms < 200
        ? 2
        : 1;
    final color = const [
      Color(0xff9295a2),
      Color(0xffff8694),
      Color(0xffffc467),
      Color(0xff55dc9a),
    ][bars];
    final caption = ms == null ? _missingPing : '到语音服务器往返 $ms 毫秒';
    return Tooltip(
      message: caption,
      child: Semantics(
        label: caption,
        excludeSemantics: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 60),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (int i = 0; i < 3; i++)
                      Container(
                        width: 2.5,
                        height: 4 + i * 3.0,
                        margin: const EdgeInsets.only(right: 1.5),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(1),
                          color: i < bars ? color : const Color(0xff555762),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 3),
                Text(
                  ms == null ? '—' : '$ms ms',
                  maxLines: 1,
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showVoiceVolume(
  BuildContext context,
  VoiceRoomController room,
  RoomMemberView member, {
  String? name,
  Portrait? photo,
}) async {
  final generation = room.callGeneration;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: Row(
        children: [
          DreamAvatar(name ?? member.nickname, size: 31, photo: photo),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              name ?? member.nickname,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 310,
        child: ListenableBuilder(
          listenable: room,
          builder: (_, _) {
            final current = room.members
                .where((m) => m.participantId == member.participantId)
                .firstOrNull;
            if (current == null || generation != room.callGeneration) {
              return const Text('这位成员已离开语音');
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '网络往返延迟',
                        style: TextStyle(color: starlight, fontSize: 13),
                      ),
                    ),
                    VoicePing(rttMs: current.rttMs),
                  ],
                ),
                if (!current.isLocal && current.rttMs == null)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      _missingPing,
                      style: TextStyle(
                        color: moonlight,
                        fontSize: 12,
                        height: 1.5,
                      ),
                    ),
                  ),
                const SizedBox(height: 16),
                if (!current.isLocal || room.bridge.platformName == 'windows')
                  RoomVolume(controller: room, member: current),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('完成'),
        ),
      ],
    ),
  );
}

class RoomVolume extends StatelessWidget {
  const RoomVolume({super.key, required this.controller, required this.member});
  final VoiceRoomController controller;
  final RoomMemberView member;

  @override
  Widget build(BuildContext context) {
    final local = member.isLocal;
    final touch = controller.bridge.platformName != 'windows';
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
                if (touch)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(
                      '$percent%',
                      style: TextStyle(
                        color: color,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  )
                else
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
            height: touch ? 48 : 36,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                activeTrackColor: color,
                inactiveTrackColor: const Color(0xFF374766),
                thumbColor: moonlight,
                thumbShape: RoundSliderThumbShape(
                  enabledThumbRadius: touch ? 10 : 6,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              ),
              child: Semantics(
                label: local ? label : '${member.nickname}的$label',
                child: Slider(
                  key: ValueKey('room_volume_${member.participantId}'),
                  allowedInteraction: touch
                      ? SliderInteraction.slideThumb
                      : SliderInteraction.tapAndSlide,
                  value: percent.toDouble(),
                  max: local ? 200 : RoomMemberView.maxListeningVolume * 100,
                  semanticFormatterCallback: (v) => '${v.round()}%',
                  onChanged: change,
                ),
              ),
            ),
          ),
          if (touch) ...[
            const Text(
              '按住圆点拖动',
              style: TextStyle(fontSize: 12, color: starlight),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(
                  tooltip: '减小 5%',
                  onPressed: percent == 0
                      ? null
                      : () => change((percent - 5).clamp(0, 200).toDouble()),
                  icon: const Icon(Icons.remove_rounded),
                ),
                Flexible(
                  child: TextButton(
                    key: ValueKey('volume_reset_${member.participantId}'),
                    onPressed: () => change(100),
                    child: const Text('还原 100%', textAlign: TextAlign.center),
                  ),
                ),
                IconButton(
                  tooltip: '增大 5%',
                  onPressed: percent == 200
                      ? null
                      : () => change((percent + 5).clamp(0, 200).toDouble()),
                  icon: const Icon(Icons.add_rounded),
                ),
              ],
            ),
          ],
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
