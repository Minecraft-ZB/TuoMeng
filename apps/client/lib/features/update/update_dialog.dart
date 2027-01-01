import 'package:flutter/material.dart';

import '../../core/models.dart';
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

  bool get _inCall => roomController.isInRoom || roomController.isInActiveCall;

  bool get _blocked =>
      roomController.isBusy ||
      (_inCall &&
          (!updateService.supportsInCallDownload ||
              roomController.connectionPhase != RoomConnectionPhase.connected));

  Future<void> _install(BuildContext context) async {
    if (_blocked) return;
    final endpoint = roomController.settings.serverUrl;
    final route = ModalRoute.of(context);
    final session = roomController.callGeneration;
    final authorized = _inCall;
    var leaving = false;

    bool canContinue() =>
        context.mounted &&
        route?.isCurrent == true &&
        roomController.settings.serverUrl == endpoint &&
        !_blocked &&
        (leaving
            ? !_inCall
            : session == roomController.callGeneration &&
                  authorized == _inCall);

    await updateService.downloadAndInstallUpdate(
      serverUrl: endpoint,
      silent: updateService.supportsAutoInstall,
      canContinue: canContinue,
      leaveCallAfterVerification: authorized
          ? () async {
              leaving = true;
              await roomController.leaveRoom();
            }
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[roomController, updateService]),
      builder: (context, _) {
        final state = updateService.state;
        final release = state.availableRelease;
        final inCall = _inCall;
        final settings = roomController.settings;
        final windows = updateService.supportsAutoInstall;
        final kind = roomController.bridge.supportedUpdateKind;
        final ios = kind == PlatformUpdateKind.iosTestFlight;
        final progress = state.downloadProgress;
        final isDownloading =
            state.phase == UpdateCheckPhase.downloading ||
            state.phase == UpdateCheckPhase.verifying ||
            state.phase == UpdateCheckPhase.checking;
        final installing = state.phase == UpdateCheckPhase.installing;
        final background = updateService.isPrefetching;
        final disabled =
            (isDownloading && !background) || installing || _blocked || state.requiresAppExit;
        final explanation = switch (kind) {
          PlatformUpdateKind.windowsInnoInstaller => '安装后托梦会自动重启，保留原来的账号和设置。',
          PlatformUpdateKind.androidApk =>
            '请在安卓系统弹窗里确认安装。如果系统询问，请允许托梦安装更新。',
          PlatformUpdateKind.iosTestFlight => 'iPhone 需要在 TestFlight 里确认更新。',
          PlatformUpdateKind.unsupported => '当前设备暂不支持应用内更新。',
        };

        return PopScope(
          canPop: !installing && !state.requiresAppExit &&
              (!state.requiresUpdate || state.phase == UpdateCheckPhase.error),
          child: AlertDialog(
            scrollable: true,
            title: Row(
              children: <Widget>[
                const Icon(Icons.system_update_alt, color: Color(0xFF34D399)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    release != null ? '托梦 ${release.version} 可更新' : '版本更新',
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 396,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '当前版本 ${state.currentVersion}  ·  构建号 ${state.currentBuildNumber}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (state.requiresUpdate)
                    const Padding(
                      padding: EdgeInsets.only(top: 8),
                      child: Text('当前版本已停止支持，请先更新后再继续使用。'),
                    ),
                  if (release != null &&
                      release.notes.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    const Text(
                      '更新内容',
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
                  Row(
                    children: <Widget>[
                      const Icon(
                        Icons.verified_user_outlined,
                        size: 16,
                        color: Color(0xFF38BDF8),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          explanation,
                          style: const TextStyle(
                            fontSize: 13,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (windows && release != null)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('以后启动时自动更新'),
                      subtitle: const Text('仅在登录页空闲时安装，通话中不会重启。'),
                      value:
                          settings.autoUpdateWhenIdle &&
                          settings.autoCheckUpdates,
                      onChanged: disabled
                          ? null
                          : (enabled) => roomController.updateAutoUpdatePrefs(
                              autoCheckUpdates: enabled ? true : null,
                              autoUpdateWhenIdle: enabled,
                            ),
                    ),
                  if (inCall && !installing) ...<Widget>[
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
                      child: Text(
                        ios
                            ? '通话结束后再前往 TestFlight 更新。'
                            : _blocked
                            ? '正在连接语音，连接完成后即可更新。'
                            : state.isPrepared
                            ? '点安装后会先断开本次语音，再启动安装。'
                            : '下载时可以继续通话。校验通过后会自动断开本次语音，再启动安装。下载或校验失败不会断开。',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFFCD34D),
                        ),
                      ),
                    ),
                  ],
                  if (isDownloading || installing) ...<Widget>[
                    const SizedBox(height: 14),
                    LinearProgressIndicator(
                      value: state.phase == UpdateCheckPhase.downloading
                          ? progress
                          : null,
                    ),
                  ],
                  if (state.message != null &&
                      (state.phase != UpdateCheckPhase.available ||
                          kind == PlatformUpdateKind.androidApk)) ...<Widget>[
                    const SizedBox(height: 10),
                    Text(
                      state.phase == UpdateCheckPhase.downloading &&
                              progress != null
                          ? '${background ? '后台预下载' : '下载中'} ${(progress * 100).round()}%'
                          : state.message!,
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
              if (!state.requiresUpdate || state.phase == UpdateCheckPhase.error) TextButton(
                onPressed: state.requiresAppExit || installing
                    ? null
                    : () async {
                        Navigator.of(context).pop();
                        if (!isDownloading && release != null) {
                          await roomController.updateAutoUpdatePrefs(
                            dismissedUpdateBuild: release.buildNumber,
                          );
                        }
                      },
                child: Text(background ? '后台继续' : isDownloading ? '取消更新' : '稍后更新'),
              ),
              if (release != null && kind != PlatformUpdateKind.unsupported)
                FilledButton.icon(
                  onPressed: disabled ? null : () => _install(context),
                  icon: Icon(
                    ios ? Icons.open_in_new : state.isPrepared ? Icons.system_update_alt : Icons.download,
                    size: 18,
                  ),
                  label: Text(
                    ios
                        ? '前往 TestFlight'
                        : background
                        ? (windows ? '下载后安装并重启' : '下载后安装')
                        : state.isPrepared
                        ? (windows ? '立即安装并重启' : '立即安装')
                        : windows
                        ? '立即更新并重启'
                        : '立即更新',
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
