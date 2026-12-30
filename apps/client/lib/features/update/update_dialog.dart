import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';

/// 自托管版本更新弹窗（支持检查结果展示、立即更新、稍后更新及通话中防打断保护）。
class UpdateDialog extends StatelessWidget {
  const UpdateDialog({
    super.key,
    required this.roomController,
    required this.updateService,
  });

  final VoiceRoomController roomController;
  final TuoMengUpdateService updateService;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[roomController, updateService]),
      builder: (context, _) {
        final state = updateService.state;
        final release = state.availableRelease;
        final inCall = roomController.isInActiveCall;
        final isDownloading = state.phase == UpdateCheckPhase.downloading ||
            state.phase == UpdateCheckPhase.verifying;

        return AlertDialog(
          title: Row(
            children: <Widget>[
              const Icon(Icons.system_update_alt, color: Color(0xFF34D399)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  release != null
                      ? '发现新版本 v${release.version}+${release.buildNumber}'
                      : '版本更新',
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '当前版本：v${state.currentVersion}+${state.currentBuildNumber}（渠道：${state.channel}）',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (release != null && release.notes.trim().isNotEmpty) ...<Widget>[
                  const SizedBox(height: 12),
                  const Text(
                    '更新说明：',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(release.notes),
                  ),
                ],
                const SizedBox(height: 12),
                const Row(
                  children: <Widget>[
                    Icon(Icons.verified_user_outlined,
                        size: 16, color: Color(0xFF38BDF8)),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '安装包安装前自动执行 Ed25519 签名 + SHA-256 双重校验',
                        style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                      ),
                    ),
                  ],
                ),
                if (inCall) ...<Widget>[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: const Color(0xFFF59E0B).withValues(alpha: 0.5),
                      ),
                    ),
                    child: const Text(
                      '当前正在语音通话中，系统已锁定自动/立即安装以防打断通话；请先离开房间再执行更新。',
                      style: TextStyle(fontSize: 12, color: Color(0xFFFCD34D)),
                    ),
                  ),
                ],
                if (isDownloading) ...<Widget>[
                  const SizedBox(height: 14),
                  LinearProgressIndicator(value: state.downloadProgress),
                ],
                if (state.message != null && state.message!.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    state.message!,
                    style: TextStyle(
                      fontSize: 13,
                      color: state.phase == UpdateCheckPhase.error
                          ? const Color(0xFFF87171)
                          : const Color(0xFFCBD5E1),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: isDownloading
                  ? null
                  : () async {
                      if (release != null) {
                        await roomController.updateAutoUpdatePrefs(
                          dismissedUpdateBuild: release.buildNumber,
                        );
                      }
                      if (context.mounted) {
                        Navigator.of(context).pop();
                      }
                    },
              child: const Text('稍后更新'),
            ),
            if (release != null)
              FilledButton.icon(
                onPressed: (isDownloading || inCall)
                    ? null
                    : () async {
                        final res = await updateService.downloadAndInstallUpdate(
                          serverUrl: roomController.settings.serverUrl,
                          silent: false,
                        );
                        if (res.requiresAppExit &&
                            roomController.bridge.supportedUpdateKind ==
                                PlatformUpdateKind.windowsInnoInstaller) {
                          exit(0);
                        }
                      },
                icon: Icon(
                  roomController.bridge.supportedUpdateKind ==
                          PlatformUpdateKind.iosTestFlight
                      ? Icons.open_in_new
                      : Icons.download,
                  size: 18,
                ),
                label: Text(
                  roomController.bridge.supportedUpdateKind ==
                          PlatformUpdateKind.iosTestFlight
                      ? '前往 TestFlight'
                      : '立即更新',
                ),
              ),
          ],
        );
      },
    );
  }
}
