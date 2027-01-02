import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:window_manager/window_manager.dart';

import '../../core/room_controller.dart';
import '../../core/screen_share.dart';
import '../dream_ui.dart';
import 'share_setup.dart';
import 'voice_network.dart';

part 'share_details.dart';
part 'share_viewer.dart';

String _name(SharedDesktop desktop) => desktop.name.trim().isEmpty ? '队友' : desktop.name.trim();

String _broadcastStatus(ScreenShareController share, {required bool narrow}) {
  final notice = share.status;
  if (notice != null) return notice;
  if (share.viewers == 0) return '等待观看';
  if (!narrow) return '${share.viewers} 人观看 · ${_pictureReading(share, sending: true)}';
  final rate = share.videoSendKbps;
  return rate == null ? '${share.viewers} 人观看' : '${share.viewers} 人 · ↑ $rate kbps';
}

Future<void> _choose(
  BuildContext context,
  VoiceRoomController room, {
  bool listOnly = false,
}) async {
  final c = room.screenShare;
  if (c == null) return;
  FocusManager.instance.primaryFocus?.unfocus();
  final session = room.callGeneration;
  if (c.streams.isEmpty && !c.sharing && !listOnly) return openShareSetup(context, room);
  final picked = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: conversationBase,
    builder: (context) => SafeArea(
      child: ListenableBuilder(
        listenable: c,
        builder: (ctx, _) => ListView(
          primary: false,
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: Text('频道共享', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            ),
            if (!listOnly && !c.sharing && c.canShare)
              ListTile(
                leading: const Icon(Icons.screen_share_outlined, color: dreamMint),
                title: const Text('共享我的屏幕', style: TextStyle(color: dreamMint)),
                onTap: c.busy ? null : () => Navigator.pop(ctx, ''),
              ),
            if (c.streams.isEmpty)
              const ListTile(
                title: Text('其他成员没有共享屏幕', style: TextStyle(color: workspaceSubtle)),
              ),
            for (final desktop in c.streams)
              ListTile(
                key: ValueKey('watch_${desktop.id}'),
                leading: const Icon(Icons.ondemand_video_rounded, color: dreamLilac),
                title: Text(_name(desktop), maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: Text(
                  c.watchingId == desktop.id ? '观看中' : '观看',
                  style: TextStyle(color: c.watchingId == desktop.id ? workspaceSubtle : dreamMint),
                ),
                onTap: () => Navigator.pop(ctx, desktop.id),
              ),
          ],
        ),
      ),
    ),
  );
  if (!context.mounted ||
      picked == null ||
      session != room.callGeneration ||
      c != room.screenShare) {
    return;
  }
  if (picked.isEmpty) return openShareSetup(context, room);
  if (c.watchingId != picked && c.streams.any((s) => s.id == picked)) await c.watch(picked);
}

void _unavailable(BuildContext context, VoiceRoomController room) {
  final message = room.isHostMuted ? '当前已被禁麦，无法共享。' : '这个频道暂时不能共享，请检查连接和权限。';
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Keeps the same stop control accessible while browsing other channels.
class ShareDockButton extends StatelessWidget {
  const ShareDockButton(this.room, {super.key, this.size = 44});
  final VoiceRoomController room;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = room.screenShare;
    if (c == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: c,
      builder: (_, child) {
        if (!c.connected && !c.sharing) return const SizedBox.shrink();
        final stop = c.sharing;
        final count = c.streams.length;
        final tip = stop
            ? '停止共享屏幕'
            : count > 0
            ? '查看频道共享 · $count 人'
            : '共享屏幕';
        return SizedBox.square(
          dimension: size,
          child: IconButton(
            key: const Key('share_dock'),
            padding: EdgeInsets.zero,
            tooltip: tip,
            color: stop
                ? dreamCoral
                : count > 0
                ? dreamMint
                : workspaceSubtle,
            icon: Badge.count(
              count: count,
              isLabelVisible: count > 0 && !stop,
              backgroundColor: dreamMint,
              textColor: railBase,
              offset: const Offset(7, -7),
              child: Icon(
                stop ? Icons.stop_screen_share_rounded : Icons.screen_share_rounded,
                size: 21,
              ),
            ),
            onPressed: stop
                ? c.stop
                : c.busy
                ? null
                : count > 0 || c.canShare
                ? () => _choose(context, room)
                : () => _unavailable(context, room),
          ),
        );
      },
    );
  }
}

/// Member view header. A single click opens a specific stream, never all of them.
class ShareStageActions extends StatelessWidget {
  const ShareStageActions(this.room, {super.key});
  final VoiceRoomController room;

  @override
  Widget build(BuildContext context) {
    final c = room.screenShare;
    if (c == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: c,
      builder: (_, child) {
        if (!c.connected && !c.sharing) return const SizedBox.shrink();
        final stop = c.sharing;
        final count = c.streams.length;
        const color = dreamMint;
        return LayoutBuilder(
          builder: (context, bounds) {
            final width = bounds.maxWidth;
            final compact = width < (count > 0 ? 222 : 112);
            if (stop && count == 0) {
              return const Text(
                '点队友调整音量',
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: workspaceSubtle, fontSize: 13),
              );
            }
            final button = Material(
              color: color.withValues(alpha: .13),
              borderRadius: BorderRadius.circular(12),
              child: Tooltip(
                message: '共享屏幕',
                child: InkWell(
                  key: const Key('share_stage'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: c.busy
                      ? null
                      : c.canShare
                      ? () => openShareSetup(context, room)
                      : () => _unavailable(context, room),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: compact ? 11 : 12),
                    child: SizedBox(
                      height: 44,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (c.busy)
                            const SizedBox.square(
                              dimension: 19,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          else
                            const Icon(Icons.screen_share_rounded, color: color, size: 20),
                          if (!compact) ...[
                            const SizedBox(width: 6),
                            const Flexible(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '共享屏幕',
                                  style: TextStyle(
                                    color: color,
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
            return Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (count > 0)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        key: const Key('share_watch'),
                        style: TextButton.styleFrom(
                          foregroundColor: dreamLilac,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        icon: const Icon(Icons.ondemand_video_rounded, size: 19),
                        label: compact && !stop
                            ? FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(count == 1 ? '观看' : '$count 人共享'),
                              )
                            : Text(
                                count == 1 ? '观看 ${_name(c.streams.first)}' : '$count 人共享',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                        onPressed: () => count == 1
                            ? c.watch(c.streams.first.id)
                            : _choose(context, room, listOnly: true),
                      ),
                    ),
                  ),
                if (!stop && count > 0) const SizedBox(width: 5),
                if (!stop && compact && width >= 142)
                  button
                else if (!stop)
                  Flexible(fit: FlexFit.loose, child: button),
              ],
            );
          },
        );
      },
    );
  }
}

/// Keep capture visible when the user switches to text or another server.
class ShareBroadcastBar extends StatelessWidget {
  const ShareBroadcastBar(this.room, {super.key});
  final VoiceRoomController room;

  @override
  Widget build(BuildContext context) {
    final c = room.screenShare;
    if (c == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: c,
      builder: (context, child) {
        if (!c.sharing) return const SizedBox.shrink();
        final width = MediaQuery.sizeOf(context).width;
        final narrow = width < 480;
        final label = c.sendingShareAudio ? '正在共享画面和声音' : '正在共享屏幕';
        final detail = _broadcastStatus(c, narrow: narrow);
        final channel = room.session?.roomName;
        return Material(
          color: const Color(0xff1c3937),
          child: SizedBox(
            height: 48,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 16),
              child: Row(
                children: [
                  if (width >= 360) ...[
                    Icon(
                      c.sendingShareAudio
                          ? Icons.surround_sound_rounded
                          : Icons.screen_share_rounded,
                      color: dreamMint,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Tooltip(
                      message: '查看共享详情 · $detail',
                      child: InkWell(
                        key: const Key('share_stats'),
                        onTap: () => _showShareDetails(context, room, c),
                        borderRadius: BorderRadius.circular(8),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Flexible(
                                    child: Text(
                                      narrow || channel == null ? label : '$label · $channel',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        height: 1.3,
                                        fontWeight: FontWeight.w700,
                                        color: dreamMint,
                                      ),
                                    ),
                                  ),
                                  Flexible(
                                    child: Text(
                                      detail,
                                      overflow: TextOverflow.ellipsis,
                                      maxLines: 1,
                                      style: const TextStyle(
                                        color: moonlight,
                                        fontSize: 12,
                                        height: 1.3,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(Icons.insights_rounded, color: dreamMint, size: 20),
                            if (!narrow)
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 6),
                                child: Text(
                                  '实时数据',
                                  style: TextStyle(color: dreamMint, fontSize: 13),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  TextButton.icon(
                    key: const Key('stop_broadcast'),
                    style: TextButton.styleFrom(
                      backgroundColor: const Color(0xff512e3b),
                      foregroundColor: dreamCoral,
                    ),
                    onPressed: c.stop,
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                    label: const Text('停止共享'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Lives above the workspace (including text channels), scoped to one call.
/// Removing a track or leaving the call disposes the renderer immediately.
class ShareLayer extends StatelessWidget {
  const ShareLayer(this.room, {super.key});
  final VoiceRoomController room;

  @override
  Widget build(BuildContext context) {
    final c = room.screenShare;
    if (c == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        return Stack(
          fit: StackFit.expand,
          children: [
            if (c.watching)
              _Viewer(key: ValueKey((room, room.callGeneration)), room: room, share: c),
            if (c.error != null)
              Positioned(
                top: c.sharing && !c.watching ? 56 : 10,
                left: 8,
                right: 8,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Material(
                    color: const Color(0xff4d2934),
                    elevation: 8,
                    borderRadius: BorderRadius.circular(12),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 510),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 12),
                            child: Icon(Icons.info_outline, color: dreamCoral, size: 20),
                          ),
                          Flexible(
                            child: Text(
                              c.error!,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: moonlight),
                            ),
                          ),
                          IconButton(
                            tooltip: '关闭共享提示',
                            onPressed: c.clearError,
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
