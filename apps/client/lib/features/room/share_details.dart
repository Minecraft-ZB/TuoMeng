part of 'share_controls.dart';

String _qualityLabel(ShareWatchQuality quality) => switch (quality) {
  ShareWatchQuality.auto => '自动',
  ShareWatchQuality.low => '省流',
  ShareWatchQuality.medium => '均衡',
  ShareWatchQuality.high => '高清',
};

({int? rate, int? width, int? height, int? fps}) _pictureSample(
  ScreenShareController c, {
  required bool sending,
}) => (
  rate: sending ? c.videoSendKbps : c.videoRecvKbps,
  width: sending ? c.videoSendWidth : c.videoRecvWidth,
  height: sending ? c.videoSendHeight : c.videoRecvHeight,
  fps: sending ? c.videoSendFps : c.videoRecvFps,
);

String _pictureReading(ScreenShareController c, {required bool sending}) {
  final (:rate, :width, :height, :fps) = _pictureSample(c, sending: sending);
  return [
    if (rate != null) '${sending ? '上行' : '下行'} $rate kbps' else '采样中',
    if (width != null && height != null) '$width × $height',
    if (fps != null) '$fps 帧/秒',
  ].join(' · ');
}

Future<void> _showShareDetails(
  BuildContext context,
  VoiceRoomController room,
  ScreenShareController share, {
  bool viewing = false,
}) async {
  final session = room.callGeneration;
  final stream = share.watchingId;
  bool current() =>
      session == room.callGeneration &&
      share == room.screenShare &&
      (viewing ? share.watching && stream == share.watchingId : share.sharing);
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    backgroundColor: conversationBase,
    constraints: const BoxConstraints(maxWidth: 584),
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
        child: ListenableBuilder(
          listenable: Listenable.merge([share, room]),
          builder: (ctx, _) {
            if (!current()) {
              return ListTile(
                title: Text(viewing ? '这路观看已结束' : '这次共享已结束'),
                trailing: TextButton(
                  onPressed: () => Navigator.pop(sheet),
                  child: const Text('关闭'),
                ),
              );
            }
            final notices = {
              if (share.watching) ?share.watchStatus,
              if (share.sharing) ?share.status,
              if (share.sharing && share.backupLimited)
                '备用线路为语音预留带宽，当前画面上限 ${ShareSettings.backupVideoKbps} kbps。',
            };
            final stats = [
              if (viewing) _PictureStats(share, sending: false),
              if (share.sharing) _PictureStats(share, sending: true),
              if (!viewing && share.watching) _PictureStats(share, sending: false),
            ];
            final wide =
                MediaQuery.sizeOf(ctx).width >= 560 && MediaQuery.textScalerOf(ctx).scale(14) <= 15;
            final route = _detailLine('本机线路', share.routeLabel);
            final delay = _detailLine('语音往返延迟', voiceNetworkReadings(room).delay);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(viewing ? Icons.tune_rounded : Icons.insights_rounded, color: dreamMint),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        viewing ? '观看画质' : '共享详情',
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭实时数据',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(sheet),
                    ),
                  ],
                ),
                if (viewing)
                  _WatchOptions(
                    share,
                    choose: (quality) {
                      if (current() && share.hasWatchLayers) {
                        unawaited(share.setWatchQuality(quality));
                      }
                    },
                  ),
                if (wide && stats.length == 2)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: stats.first),
                      const SizedBox(width: 10),
                      Expanded(child: stats.last),
                    ],
                  )
                else
                  ...stats,
                for (final status in notices)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(status, style: const TextStyle(fontSize: 13, color: dreamLilac)),
                  ),
                const SizedBox(height: 14),
                if (wide)
                  Row(
                    children: [
                      Expanded(child: route),
                      const SizedBox(width: 30),
                      Expanded(child: delay),
                    ],
                  )
                else ...[
                  route,
                  delay,
                ],
              ],
            );
          },
        ),
      ),
    ),
  );
}

class _WatchOptions extends StatelessWidget {
  const _WatchOptions(this.share, {required this.choose});
  final ScreenShareController share;
  final ValueChanged<ShareWatchQuality> choose;

  @override
  Widget build(BuildContext context) {
    final enabled = share.hasWatchLayers;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 6),
        Row(
          children: [
            for (final option in ShareWatchQuality.values) ...[
              if (option != ShareWatchQuality.auto) const SizedBox(width: 6),
              Expanded(
                child: Semantics(
                  selected: enabled && share.watchQuality == option,
                  child: TextButton(
                    key: ValueKey('watch_quality_${option.name}'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 44),
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                      backgroundColor: enabled && share.watchQuality == option
                          ? dreamMint
                          : raisedSurface,
                      foregroundColor: share.watchQuality == option ? railBase : moonlight,
                    ),
                    onPressed: enabled ? () => choose(option) : null,
                    child: FittedBox(fit: BoxFit.scaleDown, child: Text(_qualityLabel(option))),
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 7),
        Text(
          !enabled
              ? '对方只发送一种画质，目前不能切换。'
              : share.watchQuality == ShareWatchQuality.auto
              ? '根据本机和网络状况自动调节，不影响其他人。'
              : '只调整你的观看上限。网络拥堵时优先保障语音。',
          style: const TextStyle(fontSize: 13, height: 1.45, color: workspaceSubtle),
        ),
      ],
    );
  }
}

/// Display only measured samples. A dual-role user may be uploading a 720p
/// share while receiving a much lower rendition from another participant.
class _PictureStats extends StatelessWidget {
  const _PictureStats(this.share, {required this.sending});
  final ScreenShareController share;
  final bool sending;

  @override
  Widget build(BuildContext context) {
    final (:rate, :width, :height, :fps) = _pictureSample(share, sending: sending);
    final layers = sending && share.activeLayers > 1;
    final source = sending
        ? null
        : share.streams.where((s) => s.id == share.watchingId).firstOrNull;
    final heading = sending
        ? '我的共享 · ${share.viewers} 人观看'
        : source == null
        ? '正在观看'
        : '正在观看 · ${_name(source)}';
    final waiting = sending && share.viewers == 0;
    final unknown = waiting || rate == 0 ? '—' : '采样中';
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: channelBase, borderRadius: BorderRadius.circular(14)),
      child: Column(
        children: [
          Row(
            children: [
              Icon(
                sending ? Icons.north_east_rounded : Icons.south_west_rounded,
                size: 18,
                color: sending ? dreamMint : dreamLilac,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  heading,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          _detailLine(
            layers
                ? '上行合计 · ${share.activeLayers} 档'
                : sending
                ? '视频上行'
                : '视频下行',
            rate == null ? unknown : '$rate kbps',
          ),
          _detailLine(
            layers ? '最高分辨率' : '分辨率',
            width == null || height == null ? unknown : '$width × $height',
          ),
          _detailLine(layers ? '该档帧率' : '帧率', fps == null ? unknown : '$fps 帧/秒'),
        ],
      ),
    );
  }
}

Widget _detailLine(String label, String value) => Padding(
  padding: const EdgeInsets.symmetric(vertical: 2),
  child: Row(
    children: [
      Text(label, style: const TextStyle(fontSize: 14, color: workspaceSubtle)),
      const SizedBox(width: 12),
      Expanded(
        child: Text(
          value,
          textAlign: TextAlign.right,
          style: const TextStyle(fontSize: 14, color: moonlight),
        ),
      ),
    ],
  ),
);
