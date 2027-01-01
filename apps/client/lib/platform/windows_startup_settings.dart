import 'package:flutter/material.dart';

import 'platform_bridge.dart';
import 'windows_platform.dart';

class WindowsStartupSettings extends StatelessWidget {
  const WindowsStartupSettings({super.key, required this.bridge});
  final PlatformBridge bridge;

  @override
  Widget build(BuildContext context) {
    final windows = bridge;
    if (windows is! WindowsPlatformBridge) return const SizedBox.shrink();
    final shell = windows.shell;
    Future<void> apply(Future<bool> Function() write) async {
      var success = false;
      try {
        success = await write();
      } catch (_) {
        success = false;
      }
      if (!success && context.mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(const SnackBar(content: Text('未保存此项，请检查系统权限后重试。')));
      }
    }

    return ListenableBuilder(
      listenable: Listenable.merge([shell.closeToTray, shell.startup]),
      builder: (_, _) => Column(
        children: [
          if (windows.profileId == 'default')
            SwitchListTile(
              title: const Text('登录 Windows 后自动打开托梦'),
              value: shell.startup.value,
              onChanged: (v) => apply(() => shell.setStartup(v)),
            ),
          SwitchListTile(
            title: const Text('关闭窗口时收起到托盘'),
            subtitle: Text(
              shell.closeToTray.value ? '收起后语音继续，点击托盘图标即可返回。' : '关闭窗口会退出语音和托梦。',
            ),
            value: shell.closeToTray.value,
            onChanged: (v) => apply(() => shell.setCloseToTray(v)),
          ),
        ],
      ),
    );
  }
}
