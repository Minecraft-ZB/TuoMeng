import 'package:flutter/material.dart';

import 'android_platform.dart';
import 'platform_bridge.dart';

class AndroidBackgroundSettings extends StatefulWidget {
  const AndroidBackgroundSettings({super.key, required this.bridge});
  final PlatformBridge bridge;

  @override
  State<AndroidBackgroundSettings> createState() =>
      _AndroidBackgroundSettingsState();
}

class _AndroidBackgroundSettingsState extends State<AndroidBackgroundSettings>
    with WidgetsBindingObserver {
  bool? _unrestricted;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final android = widget.bridge;
    if (android is! AndroidPlatformBridge) return;
    final allowed = await android.batteryUnrestricted();
    if (mounted) setState(() => _unrestricted = allowed);
  }

  @override
  Widget build(BuildContext context) {
    final android = widget.bridge;
    if (android is! AndroidPlatformBridge) return const SizedBox.shrink();
    return ListTile(
      leading: const Icon(Icons.battery_saver_outlined),
      title: const Text('后台通话'),
      subtitle: Text(switch (_unrestricted) {
        true => '系统已允许托梦不受电池优化限制。',
        false => '锁屏或切应用容易掉线时，可在系统电池设置中把托梦设为“不限制”。',
        null => '查看托梦的系统电池设置',
      }),
      trailing: const Icon(Icons.open_in_new),
      onTap: () async {
        if (!await android.openBackgroundSettings() && context.mounted) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text('请从手机设置打开托梦的电池选项。')));
        }
      },
    );
  }
}
