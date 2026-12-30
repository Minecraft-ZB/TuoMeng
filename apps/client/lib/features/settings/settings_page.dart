import 'package:flutter/material.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../../platform/windows_platform.dart';
import '../update/update_dialog.dart';
import '../dream_ui.dart';

/// 音频处理、PTT 热键、设备选择、权限与更新设置页。
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    required this.updateService,
  });

  final VoiceRoomController controller;
  final TuoMengUpdateService updateService;

  String _routeLabel(AudioOutputRoute route) {
    return switch (route) {
      AudioOutputRoute.bluetooth => '蓝牙耳机',
      AudioOutputRoute.speaker => '扬声器外放',
      AudioOutputRoute.earpiece => '手机听筒',
      AudioOutputRoute.wiredHeadset => '有线耳机',
      AudioOutputRoute.desktopDefault => '系统默认输出',
      AudioOutputRoute.unknown => '自动路由',
    };
  }

  String _permissionLabel(MicPermissionState state) {
    return switch (state) {
      MicPermissionState.granted => '已授权',
      MicPermissionState.denied => '未授权',
      MicPermissionState.permanentlyDenied => '已被系统永久拒绝',
      MicPermissionState.restricted => '受系统限制',
      MicPermissionState.unsupported => '当前平台免申请',
    };
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[controller, updateService]),
      builder: (context, _) {
        final settings = controller.settings;
        final ap = settings.audioProcessing;
        final bridge = controller.bridge;
        final updateState = updateService.state;

        final busy =
            updateState.phase == UpdateCheckPhase.checking ||
            updateState.phase == UpdateCheckPhase.downloading ||
            updateState.phase == UpdateCheckPhase.verifying ||
            updateState.requiresAppExit;
        final inVoice =
            controller.isInRoom ||
            controller.isInActiveCall ||
            controller.isBusy;
        final canAuto = updateService.supportsAutoInstall;
        final configured = updateService.hasConfiguredPublicKey;
        final checking = updateState.phase == UpdateCheckPhase.checking;

        Future<void> showRelease() => showDialog<void>(
          context: context,
          builder: (_) => UpdateDialog(
            roomController: controller,
            updateService: updateService,
          ),
        );

        Widget page(String key, List<Widget> sections) => ListView(
          key: PageStorageKey(key),
          padding: const EdgeInsets.fromLTRB(18, 20, 18, 36),
          children: sections,
        );

        return DefaultTabController(
          length: 3,
          child: Scaffold(
            appBar: AppBar(
              title: const Text(
                '设置',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              ),
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: const TabBar(
                    labelColor: dreamMint,
                    unselectedLabelColor: starlight,
                    dividerColor: nightLine,
                    indicatorColor: dreamMint,
                    tabs: [
                      Tab(text: '语音'),
                      Tab(text: '设备'),
                      Tab(text: '更新'),
                    ],
                  ),
                ),
              ),
            ),
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: TabBarView(
                    children: [
                      page('voice', [
                        // 1. 语音输入模式与 Windows 全局 PTT
                        _SectionCard(
                          title: '发言方式',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              SegmentedButton<VoiceInputMode>(
                                segments: const <ButtonSegment<VoiceInputMode>>[
                                  ButtonSegment<VoiceInputMode>(
                                    value: VoiceInputMode.vad,
                                    icon: Icon(Icons.mic),
                                    label: Text('自由麦'),
                                  ),
                                  ButtonSegment<VoiceInputMode>(
                                    value: VoiceInputMode.ptt,
                                    icon: Icon(Icons.keyboard_voice),
                                    label: Text('按键说话'),
                                  ),
                                ],
                                selected: <VoiceInputMode>{
                                  controller.inputMode,
                                },
                                onSelectionChanged: (values) {
                                  if (values.isNotEmpty) {
                                    controller.setInputMode(values.first);
                                  }
                                },
                              ),
                              const SizedBox(height: 12),
                              if (controller.inputMode == VoiceInputMode.ptt &&
                                  bridge.supportsGlobalPtt) ...<Widget>[
                                Row(
                                  children: <Widget>[
                                    const Expanded(child: Text('全局说话键')),
                                    DropdownButton<int>(
                                      value:
                                          PttKeyBinding.presets.any(
                                            (p) =>
                                                p.virtualKeyCode ==
                                                settings.pttVirtualKeyCode,
                                          )
                                          ? settings.pttVirtualKeyCode
                                          : PttKeyBinding
                                                .defaultBinding
                                                .virtualKeyCode,
                                      items: PttKeyBinding.presets
                                          .map(
                                            (preset) => DropdownMenuItem<int>(
                                              value: preset.virtualKeyCode,
                                              child: Text(preset.displayName),
                                            ),
                                          )
                                          .toList(),
                                      onChanged: (vk) {
                                        if (vk != null) {
                                          controller.setPttBinding(
                                            PttKeyBinding.fromVirtualKeyCode(
                                              vk,
                                            ),
                                          );
                                        }
                                      },
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  '切到游戏后仍可按键发言，松开后保留  ${settings.pttReleaseDelayMs} 毫秒尾音。',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                              ] else if (controller.inputMode ==
                                  VoiceInputMode.ptt) ...<Widget>[
                                Text(
                                  '移动端在按键说话模式下，请在语音房底部按住“按住说话”按钮发言（松手延尾 ${settings.pttReleaseDelayMs}ms）。',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),

                        // 2. 音频前处理（AEC / NS / AGC 独立开关）
                        _SectionCard(
                          title: '声音处理',
                          child: Column(
                            children: <Widget>[
                              if (controller.microphoneError != null)
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    controller.microphoneError!,
                                    style: TextStyle(
                                      color: Theme.of(context).colorScheme.error,
                                      fontSize: 13,
                                    ),
                                  ),
                                  trailing: controller.isMicActivelyPublishing
                                      ? TextButton(
                                          onPressed: controller.retryMicrophoneSettings,
                                          child: const Text('重试'),
                                        )
                                      : null,
                                )
                              else if (controller.isInRoom && !controller.isMicActivelyPublishing)
                                const ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    '当前没有开麦，改动会在下次开麦时生效。',
                                    style: TextStyle(color: starlight, fontSize: 13),
                                  ),
                                ),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('回声消除'),
                                subtitle: const Text('减少队友听到的回声。外放时请让音箱远离麦克风。'),
                                value: ap.echoCancellation,
                                onChanged: (v) =>
                                    controller.updateAudioProcessing(
                                      ap.copyWith(echoCancellation: v),
                                    ),
                              ),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('背景降噪'),
                                subtitle: const Text('压制风扇、空调与键盘环境底噪'),
                                value: ap.noiseSuppression,
                                onChanged: (v) =>
                                    controller.updateAudioProcessing(
                                      ap.copyWith(noiseSuppression: v),
                                    ),
                              ),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('自动调节音量'),
                                subtitle: const Text('自动平衡说话声音忽大忽小'),
                                value: ap.autoGainControl,
                                onChanged: (v) =>
                                    controller.updateAudioProcessing(
                                      ap.copyWith(autoGainControl: v),
                                    ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),

                        _SectionCard(
                          title: '提示音',
                          child: SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('频道进出提示音'),
                            subtitle: const Text('你或队友加入、离开语音时，播放轻提示音。'),
                            value: controller.channelSoundsEnabled,
                            onChanged: controller.setChannelSoundsEnabled,
                          ),
                        ),
                      ]),
                      page('devices', [
                        // 3. 麦克风和耳机
                        _SectionCard(
                          title: '音频设备与输出路由',
                          trailing:
                              bridge.platformName == 'windows' &&
                                  controller.audioDevices.isEmpty
                              ? TextButton(
                                  onPressed: controller.refreshAudioDevices,
                                  child: const Text('加载设备'),
                                )
                              : IconButton(
                                  tooltip: '刷新设备列表',
                                  onPressed: controller.refreshAudioDevices,
                                  icon: const Icon(Icons.refresh, size: 20),
                                ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              if (bridge.platformName == 'windows') ...[
                                const Text(
                                  '要保留游戏和直播音量，在「通信」中选择「不执行任何操作」。此设置影响所有通话软件。',
                                ),
                                TextButton.icon(
                                  icon: const Icon(Icons.open_in_new, size: 18),
                                  label: const Text('打开 Windows 通信设置'),
                                  onPressed: () async {
                                    final opened =
                                        await WindowsPlatformBridge.openCommunicationsSettings();
                                    if (!opened && context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        const SnackBar(
                                          content: Text('请手动打开控制面板 → 声音 → 通信'),
                                        ),
                                      );
                                    }
                                  },
                                ),
                                const SizedBox(height: 8),
                              ],
                              if (bridge
                                  .supportsExplicitAudioDeviceSelection) ...<
                                Widget
                              >[
                                const Text(
                                  '输入设备（麦克风）',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 6),
                                if (controller.inputDevices.isEmpty)
                                  Text(
                                    bridge.platformName == 'windows'
                                        ? '默认使用系统设备。点击“加载设备”或加入语音后可切换。'
                                        : '加入语音后可以切换麦克风。',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF94A3B8),
                                    ),
                                  )
                                else
                                  DropdownButtonFormField<String>(
                                    initialValue:
                                        controller.inputDevices.any(
                                          (d) =>
                                              d.id ==
                                              settings.selectedInputDeviceId,
                                        )
                                        ? settings.selectedInputDeviceId
                                        : controller.inputDevices.first.id,
                                    isExpanded: true,
                                    items: controller.inputDevices
                                        .map(
                                          (d) => DropdownMenuItem<String>(
                                            value: d.id,
                                            child: Text(
                                              d.label,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        )
                                        .toList(),
                                    onChanged: (id) {
                                      if (id != null) {
                                        controller.selectInputDevice(id);
                                      }
                                    },
                                  ),
                                const SizedBox(height: 12),
                                const Text(
                                  '输出设备（耳机 / 扬声器）',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 6),
                                if (controller.outputDevices.isEmpty)
                                  const Text(
                                    '使用系统默认输出设备（热插拔耳机将自动刷新）',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF94A3B8),
                                    ),
                                  )
                                else
                                  DropdownButtonFormField<String>(
                                    initialValue:
                                        controller.outputDevices.any(
                                          (d) =>
                                              d.id ==
                                              settings.selectedOutputDeviceId,
                                        )
                                        ? settings.selectedOutputDeviceId
                                        : controller.outputDevices.first.id,
                                    isExpanded: true,
                                    items: controller.outputDevices
                                        .map(
                                          (d) => DropdownMenuItem<String>(
                                            value: d.id,
                                            child: Text(
                                              d.label,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        )
                                        .toList(),
                                    onChanged: (id) {
                                      if (id != null) {
                                        controller.selectOutputDevice(id);
                                      }
                                    },
                                  ),
                              ],
                              if (bridge
                                  .supportsAudioOutputRouteSwitch) ...<Widget>[
                                Text(
                                  '当前输出路由：${_routeLabel(controller.currentOutputRoute)}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children:
                                      <AudioOutputRoute>[
                                        AudioOutputRoute.bluetooth,
                                        AudioOutputRoute.speaker,
                                        AudioOutputRoute.earpiece,
                                      ].map((route) {
                                        final selected =
                                            controller.currentOutputRoute ==
                                            route;
                                        return ChoiceChip(
                                          label: Text(_routeLabel(route)),
                                          selected: selected,
                                          onSelected: (_) => controller
                                              .selectAudioOutputRoute(route),
                                        );
                                      }).toList(),
                                ),
                              ],
                              const SizedBox(height: 10),
                              const Text(
                                '切换耳机或重新连接后，手动静音会保持开启。',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF94A3B8),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),

                        // 4. 麦克风权限与隔离身份信息
                        _SectionCard(
                          title: '麦克风权限',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Text(
                                      '麦克风权限：${_permissionLabel(controller.micPermission)}',
                                    ),
                                  ),
                                  if (controller.micPermission ==
                                      MicPermissionState.permanentlyDenied)
                                    OutlinedButton(
                                      onPressed:
                                          controller.openSystemAppSettings,
                                      child: const Text('去系统设置开启'),
                                    )
                                  else if (controller.micPermission !=
                                      MicPermissionState.granted)
                                    OutlinedButton(
                                      onPressed: controller
                                          .requestMicrophonePermission,
                                      child: const Text('申请权限'),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                      ]),
                      page('updates', [
                        _SectionCard(
                          title: '软件更新',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const SoundGlyph(size: 34),
                                  const SizedBox(width: 16),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const Text(
                                          '托梦   DreamLink',
                                          style: TextStyle(
                                            fontSize: 18,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        Text(
                                          '当前版本  ${updateState.currentVersion}',
                                          style: const TextStyle(
                                            color: starlight,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 18),
                              if (updateState.phase ==
                                      UpdateCheckPhase.downloading ||
                                  updateState.phase ==
                                      UpdateCheckPhase.verifying)
                                LinearProgressIndicator(
                                  value: updateState.downloadProgress,
                                ),
                              if (!configured ||
                                  inVoice ||
                                  updateState.message?.isNotEmpty == true)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    bottom: 12,
                                    top: 6,
                                  ),
                                  child: Text(
                                    !configured
                                        ? '此安装包尚未开通应用内更新。'
                                        : inVoice
                                        ? '离开语音后就可以更新，不会打断通话。'
                                        : updateState.phase ==
                                              UpdateCheckPhase.upToDate
                                        ? '已经是最新版本'
                                        : updateState.message ?? '',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      color: starlight,
                                      height: 1.5,
                                    ),
                                  ),
                                ),
                              FilledButton.icon(
                                onPressed: busy || inVoice || !configured
                                    ? null
                                    : () async {
                                        if (updateState.hasAvailableUpdate) {
                                          return showRelease();
                                        }
                                        final result = await updateService
                                            .checkForUpdates(
                                              serverUrl: settings.serverUrl,
                                            );
                                        if (context.mounted &&
                                            result.hasAvailableUpdate &&
                                            ModalRoute.isCurrentOf(context) ==
                                                true) {
                                          await showRelease();
                                        }
                                      },
                                icon: Icon(
                                  updateState.hasAvailableUpdate
                                      ? Icons.system_update_alt_rounded
                                      : Icons.refresh_rounded,
                                  size: 19,
                                ),
                                label: Text(
                                  checking
                                      ? '正在检查…'
                                      : updateState.hasAvailableUpdate
                                      ? '查看新版 ${updateState.availableRelease!.version}'
                                      : '检查更新',
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        _SectionCard(
                          title: '启动时',
                          child: Column(
                            children: [
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('自动检查更新'),
                                subtitle: Text(
                                  canAuto
                                      ? '发现新版时提醒我，可选择立即更新或稍后再说。'
                                      : '发现新版时提醒我，安装时需要系统确认。',
                                ),
                                value: settings.autoCheckUpdates,
                                onChanged: configured && !busy
                                    ? (value) =>
                                          controller.updateAutoUpdatePrefs(
                                            autoCheckUpdates: value,
                                            autoUpdateWhenIdle: value
                                                ? null
                                                : false,
                                          )
                                    : null,
                              ),
                              if (canAuto)
                                SwitchListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('空闲时自动更新'),
                                  subtitle: const Text(
                                    '在登录页自动下载安装并重启托梦，保留账号和设置。',
                                  ),
                                  value:
                                      settings.autoUpdateWhenIdle &&
                                      settings.autoCheckUpdates,
                                  onChanged: configured && !busy
                                      ? (value) =>
                                            controller.updateAutoUpdatePrefs(
                                              autoCheckUpdates: value
                                                  ? true
                                                  : null,
                                              autoUpdateWhenIdle: value,
                                            )
                                      : null,
                                ),
                            ],
                          ),
                        ),
                      ]),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.title, required this.child, this.trailing});

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: nightPanel,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: dreamMint,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}
