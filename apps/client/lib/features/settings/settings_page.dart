import 'package:flutter/material.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../../platform/windows_platform.dart';
import '../update/update_dialog.dart';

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

        return Scaffold(
          appBar: AppBar(
            title: const Text('语音与客户端设置'),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              // 1. 语音输入模式与 Windows 全局 PTT
              _SectionCard(
                title: '语音输入模式（VAD / 按键说话）',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SegmentedButton<VoiceInputMode>(
                      segments: const <ButtonSegment<VoiceInputMode>>[
                        ButtonSegment<VoiceInputMode>(
                          value: VoiceInputMode.vad,
                          icon: Icon(Icons.mic),
                          label: Text('自由麦（VAD）'),
                        ),
                        ButtonSegment<VoiceInputMode>(
                          value: VoiceInputMode.ptt,
                          icon: Icon(Icons.keyboard_voice),
                          label: Text('按键说话（PTT）'),
                        ),
                      ],
                      selected: <VoiceInputMode>{controller.inputMode},
                      onSelectionChanged: (values) {
                        if (values.isNotEmpty) {
                          controller.setInputMode(values.first);
                        }
                      },
                    ),
                    const SizedBox(height: 12),
                    if (bridge.supportsGlobalPtt) ...<Widget>[
                      Row(
                        children: <Widget>[
                          const Expanded(
                            child: Text('Windows 后台全局按键（含鼠标侧键）'),
                          ),
                          DropdownButton<int>(
                            value: PttKeyBinding.presets.any(
                              (p) => p.virtualKeyCode == settings.pttVirtualKeyCode,
                            )
                                ? settings.pttVirtualKeyCode
                                : PttKeyBinding.defaultBinding.virtualKeyCode,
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
                                  PttKeyBinding.fromVirtualKeyCode(vk),
                                );
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '采用 Win32 只读状态轮询（不吞游戏按键、无需管理员权限、不注入游戏），松手延尾 ${settings.pttReleaseDelayMs}ms；键位读取异常或麦克风断开会自动安全静音。',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ] else ...<Widget>[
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
                title: '麦克风音频前处理（WebRTC APM）',
                child: Column(
                  children: <Widget>[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('回声消除（AEC）'),
                      subtitle: const Text('消除音箱或耳机漏音引起的回声'),
                      value: ap.echoCancellation,
                      onChanged: (v) => controller.updateAudioProcessing(
                        ap.copyWith(echoCancellation: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('背景降噪（NS）'),
                      subtitle: const Text('压制风扇、空调与键盘环境底噪'),
                      value: ap.noiseSuppression,
                      onChanged: (v) => controller.updateAudioProcessing(
                        ap.copyWith(noiseSuppression: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自动增益（AGC）'),
                      subtitle: const Text('自动平衡说话声音忽大忽小'),
                      value: ap.autoGainControl,
                      onChanged: (v) => controller.updateAudioProcessing(
                        ap.copyWith(autoGainControl: v),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 3. 音频设备与输出路由
              _SectionCard(
                title: '音频设备与输出路由',
                trailing: bridge.platformName == 'windows' &&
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
                        '看直播或游戏音量变小？Windows 声音 → 通信 → 不执行任何操作（影响所有通话软件）',
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('打开 Windows 通信设置'),
                        onPressed: () async {
                          final opened = await WindowsPlatformBridge
                              .openCommunicationsSettings();
                          if (!opened && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('请手动打开控制面板 → 声音 → 通信'),
                              ),
                            );
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (bridge.supportsExplicitAudioDeviceSelection) ...<Widget>[
                      const Text('输入设备（麦克风）',
                          style: TextStyle(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 6),
                      if (controller.inputDevices.isEmpty)
                        Text(
                          bridge.platformName == 'windows'
                              ? '默认使用系统设备。点击“加载设备”或加入语音后可切换。'
                              : '尚未枚举到独立麦克风列表（进入房间或连接耳机后点击刷新）',
                          style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                        )
                      else
                        DropdownButtonFormField<String>(
                          initialValue: controller.inputDevices.any(
                            (d) => d.id == settings.selectedInputDeviceId,
                          )
                              ? settings.selectedInputDeviceId
                              : controller.inputDevices.first.id,
                          isExpanded: true,
                          items: controller.inputDevices
                              .map(
                                (d) => DropdownMenuItem<String>(
                                  value: d.id,
                                  child: Text(d.label, overflow: TextOverflow.ellipsis),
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
                      const Text('输出设备（耳机 / 扬声器）',
                          style: TextStyle(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 6),
                      if (controller.outputDevices.isEmpty)
                        const Text(
                          '使用系统默认输出设备（热插拔耳机将自动刷新）',
                          style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                        )
                      else
                        DropdownButtonFormField<String>(
                          initialValue: controller.outputDevices.any(
                            (d) => d.id == settings.selectedOutputDeviceId,
                          )
                              ? settings.selectedOutputDeviceId
                              : controller.outputDevices.first.id,
                          isExpanded: true,
                          items: controller.outputDevices
                              .map(
                                (d) => DropdownMenuItem<String>(
                                  value: d.id,
                                  child: Text(d.label, overflow: TextOverflow.ellipsis),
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
                    if (bridge.supportsAudioOutputRouteSwitch) ...<Widget>[
                      Text(
                        '当前输出路由：${_routeLabel(controller.currentOutputRoute)}',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <AudioOutputRoute>[
                          AudioOutputRoute.bluetooth,
                          AudioOutputRoute.speaker,
                          AudioOutputRoute.earpiece,
                        ].map((route) {
                          final selected = controller.currentOutputRoute == route;
                          return ChoiceChip(
                            label: Text(_routeLabel(route)),
                            selected: selected,
                            onSelected: (_) =>
                                controller.selectAudioOutputRoute(route),
                          );
                        }).toList(),
                      ),
                    ],
                    const SizedBox(height: 10),
                    const Text(
                      '安全承诺：切换耳机、蓝牙断开或断网重连后，如果你原本已手动静音，客户端绝不会自动开麦。',
                      style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 4. 麦克风权限与隔离身份信息
              _SectionCard(
                title: '权限与多身份配置',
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
                            onPressed: controller.openSystemAppSettings,
                            child: const Text('去系统设置开启'),
                          )
                        else if (controller.micPermission !=
                            MicPermissionState.granted)
                          OutlinedButton(
                            onPressed: controller.requestMicrophonePermission,
                            child: const Text('申请权限'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '运行平台：${bridge.platformName} · 身份 Profile：${bridge.profileId}',
                      style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 5. 自托管软件更新设置
              _SectionCard(
                title: '软件版本与自托管更新',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '当前版本：v${updateState.currentVersion}+${updateState.currentBuildNumber} · 渠道：${updateState.channel}',
                    ),
                    const SizedBox(height: 4),
                    Text(
                      updateService.hasConfiguredPublicKey
                          ? '已内置 Ed25519 更新验签公钥'
                          : '未注入 TUOMENG_UPDATE_PUBKEY（开发模式，自动更新验签跳过）',
                      style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启动时自动检查更新'),
                      subtitle: const Text('失败或断网绝不阻碍启动和进房'),
                      value: settings.autoCheckUpdates,
                      onChanged: (v) => controller.updateAutoUpdatePrefs(
                        autoCheckUpdates: v,
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('空闲时自动下载并安装更新'),
                      subtitle: const Text('仅在未进入语音房时触发，通话中严禁打断'),
                      value: settings.autoUpdateWhenIdle,
                      onChanged: (v) => controller.updateAutoUpdatePrefs(
                        autoUpdateWhenIdle: v,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: <Widget>[
                        FilledButton.tonalIcon(
                          onPressed: updateState.phase == UpdateCheckPhase.checking
                              ? null
                              : () async {
                                  final snap = await updateService.checkForUpdates(
                                    serverUrl: settings.serverUrl,
                                  );
                                  if (context.mounted && snap.hasAvailableUpdate) {
                                    await showDialog<void>(
                                      context: context,
                                      builder: (_) => UpdateDialog(
                                        roomController: controller,
                                        updateService: updateService,
                                      ),
                                    );
                                  }
                                },
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('立即检查更新'),
                        ),
                        if (updateState.hasAvailableUpdate)
                          FilledButton.icon(
                            onPressed: () {
                              showDialog<void>(
                                context: context,
                                builder: (_) => UpdateDialog(
                                  roomController: controller,
                                  updateService: updateService,
                                ),
                              );
                            },
                            icon: const Icon(Icons.system_update_alt, size: 18),
                            label: Text(
                              '查看新版本 v${updateState.availableRelease!.version}',
                            ),
                          ),
                      ],
                    ),
                    if (updateState.message != null &&
                        updateState.message!.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        updateState.message!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFCBD5E1),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.child,
    this.trailing,
  });

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize: 15,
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
