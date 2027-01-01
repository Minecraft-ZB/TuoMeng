import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../platform/android_background_settings.dart';
import '../../platform/windows_startup_settings.dart';
import 'game_settings.dart';

import '../../core/direct_network.dart';
import '../../core/diagnostics.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../../platform/playback_suppression.dart';
import '../../platform/windows_platform.dart';
import '../update/update_dialog.dart';
import '../dream_ui.dart';
import 'echo_test_dialog.dart';
import 'diagnostic_settings.dart';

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
        final windows = bridge.platformName == 'windows';
        final allowPtt = controller.supportsPushToTalk;
        final updateState = updateService.state;

        final busy =
            updateState.phase == UpdateCheckPhase.checking ||
            updateState.phase == UpdateCheckPhase.downloading ||
            updateState.phase == UpdateCheckPhase.verifying ||
            updateState.phase == UpdateCheckPhase.installing ||
            updateState.requiresAppExit;
        final inVoice = controller.isInRoom || controller.isInActiveCall;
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

        return _SettingsShell(controller:controller,pages:[
                      page('voice', [
                        // 1. 语音输入模式与 Windows 全局 PTT
                        _SectionCard(
                          title: allowPtt ? '发言方式' : '语音设置',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              if (allowPtt)
                                SegmentedButton<VoiceInputMode>(
                                  segments:
                                      const <ButtonSegment<VoiceInputMode>>[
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
                              if (allowPtt) const SizedBox(height: 12),
                              if (allowPtt &&
                                  controller.inputMode == VoiceInputMode.ptt &&
                                  bridge.supportsGlobalPtt) ...<Widget>[
                                Row(
                                  children: <Widget>[
                                    const Expanded(child: Text('全局说话键')),
                                    Flexible(child:OutlinedButton.icon(
                                      key:const Key('record_talk_key'),
                                      onPressed:()=>recordTalkKey(context,controller),
                                      icon:const Icon(Icons.keyboard_rounded,size:18),
                                      label:Text(settings.pttKeyBinding.displayName,maxLines:1,overflow:TextOverflow.ellipsis),
                                    )),
                                  ],
                                ),
                                SettingRange(
                                  label:'松手后保留尾音',current:settings.pttReleaseDelayMs,duration:true,
                                  onEnd:(v)=>controller.setGameTools(releaseMs:v),
                                ),
                              ],
                              if (allowPtt)
                                const Divider(height: 16, color: nightLine),
                              _VoiceQualityPicker(controller),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),

                        // 2. 音频前处理（AEC / NS / AGC 独立开关）
                        _SectionCard(
                          title: '声音处理',
                          child: Column(
                            children: <Widget>[
                              if (windows) ...[
                                _MicrophoneGain(controller),
                                const SizedBox(height:8),
                                VoiceMeter(controller),
                                SettingRange(label:'说话指示灯灵敏度',current:settings.voiceSensitivity,onEnd:controller.setVoiceSensitivity),
                                const Text('调高后，轻声说话也容易亮起。只影响指示灯，不会改变通话音量。',style:TextStyle(color:starlight,fontSize:12)),
                                const Divider(height: 16, color: nightLine),
                              ],
                              if (controller.microphoneError != null)
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    controller.microphoneError!,
                                    style: TextStyle(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.error,
                                      fontSize: 13,
                                    ),
                                  ),
                                  trailing: controller.isMicActivelyPublishing
                                      ? TextButton(
                                          onPressed: controller
                                              .retryMicrophoneSettings,
                                          child: const Text('重试'),
                                        )
                                      : null,
                                )
                              else if (controller.isInRoom &&
                                  !controller.isMicActivelyPublishing)
                                const ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(
                                    '当前没有开麦，改动会在下次开麦时生效。',
                                    style: TextStyle(
                                      color: starlight,
                                      fontSize: 13,
                                    ),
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
                              if (windows) ...[
                                SwitchListTile(
                                  key: const Key('playback_suppression'),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('外放串音抑制'),
                                  subtitle: const Text(
                                    '通话开麦时，在本机对照当前输出设备。参考声音不会保存或上传。',
                                  ),
                                  value: settings.playbackSuppressionEnabled,
                                  onChanged: controller.setPlaybackSuppression,
                                ),
                                if (settings.playbackSuppressionEnabled)
                                  _PlaybackPanel(controller),
                                EchoTestButton(controller),
                              ],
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
                              if (windows)
                                SwitchListTile(
                                  key: const Key('windows_enhanced_noise'),
                                  contentPadding: EdgeInsets.zero,
                                  title: const Text('增强降噪'),
                                  subtitle: const Text(
                                    '在本机用 RNNoise 进一步压低键盘和环境杂音。约增加 10 毫秒处理时间，轻声说话时可能影响清晰度。',
                                  ),
                                  value: settings.enhancedNoiseSuppression,
                                  onChanged: (enabled) async {
                                    final error = await controller
                                        .setEnhancedNoiseSuppression(enabled);
                                    if (error != null && context.mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(content: Text(error)),
                                      );
                                    }
                                  },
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

                        if (directNetwork.supported) ...[
                          _SectionCard(
                            title: '网络连接',
                            child: ValueListenableBuilder<bool>(
                              valueListenable: directNetwork.enabled,
                              builder: (context, enabled, _) => SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('优先直连语音服务器'),
                                subtitle: windows
                                    ? const Text(
                                        '仅影响托梦。优先用本机网络，直连受限时沿用系统线路。切换后请重新加入语音。',
                                      )
                                    : ValueListenableBuilder<AndroidRouteStatus>(
                                        valueListenable: directNetwork.androidStatus,
                                        builder: (_, status, _) => Text(
                                          !enabled
                                              ? '已关闭，跟随系统网络。'
                                              : switch (status) {
                                                  AndroidRouteStatus.physical =>
                                                    '本机网络可达当前服务器，进语音时优先尝试直连。',
                                                  AndroidRouteStatus.checking =>
                                                    '正在检查本机网络…',
                                                  AndroidRouteStatus.system =>
                                                    '正在使用系统默认网络。进语音前会重新检查。',
                                                  AndroidRouteStatus.fallback =>
                                                    '暂时无法确认直连，跟随系统网络，可能经过 VPN。',
                                                },
                                        ),
                                      ),
                                value: enabled,
                                onChanged: directNetwork.change,
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                        ],
                        if (windows) ...[
                          _SectionCard(title:'游戏快捷工具',child:GameSettings(controller)),
                          const SizedBox(height:14),
                          WindowsStartupSettings(bridge:bridge),
                        ],
                        AndroidBackgroundSettings(bridge:bridge),
                        _SectionCard(
                          title: '提示音',
                          child: SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('频道进出提示音'),
                            subtitle: Text(
                              allowPtt
                                  ? '进出频道、切换闭耳，以及你或队友手动开关自由麦时播放。按键说话时不会反复响。'
                                  : '进出频道、切换闭耳，以及你或队友手动开关麦克风时播放。',
                            ),
                            value: controller.channelSoundsEnabled,
                            onChanged: controller.setChannelSoundsEnabled,
                          ),
                        ),
                      ]),
                      page('devices', [
                        // 3. 麦克风和耳机
                        _SectionCard(
                          title: windows ? '通话设备' : '音频设备与输出路由',
                          trailing: windows && controller.audioDevices.isEmpty
                              ? TextButton(
                                  onPressed: controller.refreshAudioDevices,
                                  child: const Text('刷新设备'),
                                )
                              : IconButton(
                                  tooltip: '刷新设备列表',
                                  onPressed: controller.refreshAudioDevices,
                                  icon: const Icon(Icons.refresh, size: 20),
                                ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              if (windows) ...[
                                _WindowsDevicePicker(controller, input: true),
                                const SizedBox(height: 18),
                                _WindowsDevicePicker(controller, input: false),
                                if (controller.audioDeviceWarning
                                    case final warning?)
                                  _AudioWarning(warning),
                                const SizedBox(height: 10),
                                Text(
                                  controller.audioDevices.isEmpty
                                      ? '未找到可用设备，请检查连接后点「刷新设备」。'
                                      : '选「跟随系统」后，托梦会随 Windows 的默认设备一起切换。',
                                  style: const TextStyle(
                                    color: starlight,
                                    fontSize: 13,
                                    height: 1.5,
                                  ),
                                ),
                                const Divider(height: 28, color: nightLine),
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
                              ] else if (bridge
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
                                    '加入语音后可以切换麦克风。',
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
                                  controller.isInRoom
                                      ? '当前声音从${_routeLabel(controller.currentOutputRoute)}播放'
                                      : '加入语音后可在底部切换免提和听筒。',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                if (controller.isInRoom) Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children:
                                      <AudioOutputRoute>[
                                        AudioOutputRoute.speaker,
                                        AudioOutputRoute.earpiece,
                                        for (final route in [
                                          AudioOutputRoute.bluetooth,
                                          AudioOutputRoute.wiredHeadset,
                                        ])
                                          if (controller.outputDevices.any(
                                            (d) => d.route == route,
                                          )) route,
                                      ].map((route) {
                                        final selected =
                                            controller.currentOutputRoute ==
                                            route;
                                        return ChoiceChip(
                                          label: Text(_routeLabel(route)),
                                          selected: selected,
                                          onSelected: controller.switchingOutput ||
                                                  controller.isInterruptedBySystem
                                              ? null
                                              : (_) async {
                                                  final call = controller.callGeneration;
                                                  await controller.selectAudioOutputRoute(route);
                                                  if (context.mounted &&
                                                      call == controller.callGeneration &&
                                                      controller.currentOutputRoute != route) {
                                                    ScaffoldMessenger.of(context).showSnackBar(
                                                      const SnackBar(content: Text('手机没有切换到所选设备，请检查通话输出。')),
                                                    );
                                                  }
                                                },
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
                                        : updateState.phase ==
                                              UpdateCheckPhase.upToDate
                                        ? '已经是最新版本'
                                        : updateState.message ??
                                              (updateService
                                                      .supportsInCallDownload
                                                  ? '可边通话边下载。手动点更新后，校验通过才会断开语音并安装。'
                                                  : '可在通话中检查新版，通话结束后再安装。'),
                                    style: const TextStyle(
                                      fontSize: 13,
                                      color: starlight,
                                      height: 1.5,
                                    ),
                                  ),
                                ),
                              FilledButton.icon(
                                onPressed:
                                    busy || controller.isBusy || !configured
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
                                    '只在登录页空闲时自动安装并重启，不会打断通话。',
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
                        if (Diagnostics.instance case final log?) ...[
                          const SizedBox(height: 16),
                          _SectionCard(
                            title: '运行诊断',
                            child: DiagnosticSettings(log),
                          ),
                        ],
                      ]),

          ]);
      },
    );
  }
}

class _SettingsShell extends StatefulWidget {
  const _SettingsShell({required this.pages,required this.controller});
  final VoiceRoomController controller;
  final List<Widget> pages;
  @override State<_SettingsShell> createState()=>_SettingsShellState();
}

class _SettingsShellState extends State<_SettingsShell>{
  static const labels=['语音','设备','更新'];
  static const icons=[Icons.graphic_eq_rounded,Icons.headphones_rounded,Icons.system_update_alt_rounded];

  @override void initState(){
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_onEscape);
    widget.controller.showAudioSettings(true);
  }

  @override void dispose(){
    widget.controller.showAudioSettings(false);
    FocusManager.instance.removeEarlyKeyEventHandler(_onEscape);
    super.dispose();
  }

  KeyEventResult _onEscape(KeyEvent event){
    if(event is! KeyDownEvent || event.logicalKey!=LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    return close()?KeyEventResult.handled:KeyEventResult.ignored;
  }

  bool close(){
    if(!mounted || ModalRoute.of(context)?.isCurrent!=true || !Navigator.canPop(context)) return false;
    Navigator.pop(context);
    return true;
  }

  @override Widget build(BuildContext context){
    final pages=widget.pages;
    final wide = MediaQuery.sizeOf(context).width >= 900;
    return Focus(autofocus:true,child:DefaultTabController(
        length:pages.length,
        child:Scaffold(
          appBar:AppBar(
            title:const Text('设置',style:TextStyle(fontSize:20,fontWeight:FontWeight.bold)),
            actions:[
              if(wide) Padding(padding:const EdgeInsets.only(right:18),
                child:TextButton.icon(onPressed:close,icon:const Icon(Icons.close_rounded,size:19), label:const Text('Esc'))),
            ],
            bottom:wide?null:const TabBar(
              labelColor:dreamMint,unselectedLabelColor:starlight,indicatorColor:dreamMint,dividerColor:workspaceLine,
              tabs:[Tab(text:'语音'),Tab(text:'设备'),Tab(text:'更新')]),
          ),
          body:SafeArea(child:Center(child:ConstrainedBox(
            constraints:BoxConstraints(maxWidth:wide?1100:760),
            child:Row(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
              if(wide) ...[
                Builder(builder:(ctx){
                  final tabs = DefaultTabController.of(ctx);
                  return SizedBox(width:200,child:ListenableBuilder(listenable:tabs,builder:(_,_)=>ListView(
                    primary:false,
                    padding:const EdgeInsets.fromLTRB(10,20,16,16),
                    children:[for(var i=0;i<labels.length;i++)
                      ListTile(leading:Icon(icons[i]),title:Text(labels[i]),
                        selected:tabs.index==i,selectedTileColor:raisedSurface,selectedColor:dreamMint,
                        shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(9)),
                        onTap:()=>tabs.animateTo(i)),
                    ]),
                  ));
                }),
                const VerticalDivider(color:workspaceLine,width:1),
              ],
              Expanded(child:TabBarView(children:pages)),
            ]),
          ))),
        ),
    ));
  }
}

class _PlaybackPanel extends StatelessWidget {
  const _PlaybackPanel(this.controller);
  final VoiceRoomController controller;

  static String _label(PlaybackMode mode) => switch (mode) {
    PlaybackMode.auto => '自动识别',
    PlaybackMode.headphones => '耳机',
    PlaybackMode.speaker => '普通音箱',
    PlaybackMode.bluetooth => '蓝牙音箱',
  };

  @override
  Widget build(BuildContext context) {
    final settings = controller.settings;
    final selected = settings.playbackMode;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 4, bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
      decoration: BoxDecoration(
        color: nightBase,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: nightLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              const Text('处理模式', style: TextStyle(color: moonlight)),
              DropdownButtonHideUnderline(
                child: DropdownButton<PlaybackMode>(
                  key: const Key('playback_mode'),
                  value: selected,
                  borderRadius: BorderRadius.circular(8),
                  items: [
                    for (final mode in PlaybackMode.values)
                      DropdownMenuItem(
                        value: mode,
                        child: Text(
                          _label(mode),
                          style: const TextStyle(
                            color: dreamMint,
                            fontSize: 14,
                          ),
                        ),
                      ),
                  ],
                  onChanged: (mode) {
                    if (mode != null && mode != selected) {
                      controller.setPlaybackSuppression(true, mode: mode);
                    }
                  },
                ),
              ),
            ],
          ),
          ValueListenableBuilder<PlaybackReport>(
            valueListenable: controller.playbackReport,
            builder: (context, report, _) {
              final mode = report.mode ?? selected;
              final detected =
                  selected == PlaybackMode.auto && report.mode != null
                  ? '${_label(mode)} · '
                  : '';
              final (color, status) = switch (report.state) {
                PlaybackState.off => (starlight, '开麦后检测'),
                PlaybackState.starting => (starlight, '正在连接输出设备'),
                PlaybackState.unavailable => (dreamCoral, '暂时不可用，请检查输出设备'),
                PlaybackState.headphones => (starlight, '已跳过外放处理'),
                PlaybackState.waiting => (starlight, '等待音箱播放声音'),
                PlaybackState.learning => (dreamLilac, '尚未匹配到回声'),
                PlaybackState.matched => (dreamMint, '已识别回声'),
                PlaybackState.doubleTalk => (dreamMint, '双方同时说话，优先保护你的声音'),
              };
              final readings = [
                if (report.delayMs case final delay?) '回声延迟约 $delay ms',
                if (report.reductionDb case final db?) '整体压低 $db dB',
              ];
              final bluetooth = mode == PlaybackMode.bluetooth;
              final hints = [
                if (mode == PlaybackMode.headphones)
                  '耳机模式保留上方的回声消除设置。'
                else
                  '仅统计匹配时段的整体压低量，不能代表回声消除率。',
                if (bluetooth && selected == PlaybackMode.auto)
                  '蓝牙耳机请手选「耳机」。',
                if (bluetooth && settings.audioProcessing.autoGainControl)
                  '仍有回声可试着关闭「自动调节音量」。',
              ];
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.graphic_eq_rounded, color: color, size: 18),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '$detected$status',
                          key: const Key('playback_status'),
                          style: TextStyle(
                            color: color,
                            fontSize: 14,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                  Material(color:Colors.transparent,child:ExpansionTile(
                    key: const Key('playback_details'),
                    tilePadding:EdgeInsets.zero,
                    title:const Text('查看诊断详情',style:TextStyle(fontSize:13,color:starlight)),
                    childrenPadding:const EdgeInsets.only(bottom:8),
                    expandedCrossAxisAlignment:CrossAxisAlignment.start,
                    children:[
                  if (mode != PlaybackMode.headphones)
                    Text(
                      readings.isNotEmpty
                          ? readings.join('  ·  ')
                          : switch (report.state) {
                              PlaybackState.matched ||
                              PlaybackState.doubleTalk => '正在估算延迟和压低量。',
                              _ => '识别到回声后显示估计延迟和压低量。',
                            },
                      style: const TextStyle(
                        color: moonlight,
                        fontSize: 13,
                        height: 1.65,
                      ),
                    ),
                  Text(
                    hints.join(),
                    style: const TextStyle(
                      color: starlight,
                      fontSize: 12,
                      height: 1.5,
                    ),
                  ),
                ])),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _VoiceQualityPicker extends StatelessWidget {
  const _VoiceQualityPicker(this.controller);
  final VoiceRoomController controller;

  String get _outgoing {
    if (controller.connectionPhase != RoomConnectionPhase.connected) {
      return '等待连接';
    }
    if (!controller.isMicActivelyPublishing) return '未发送';
    final rate = controller.networkMetrics.sendKbps;
    if (rate == null || !rate.isFinite || rate < 0) return '采样中';
    return '${rate.toStringAsFixed(1)} kbps';
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        children: [
          const Text('语音音质', style: TextStyle(fontWeight: FontWeight.w600)),
          DropdownButtonHideUnderline(
            child: DropdownButton<VoiceQuality>(
              key: const Key('voice_quality'),
              value: controller.settings.voiceQuality,
              borderRadius: BorderRadius.circular(8),
              items: [
                for (final quality in VoiceQuality.values)
                  DropdownMenuItem(
                    value: quality,
                    child: Text(
                      '${quality.label} · 上限 ${quality.kbps} kbps',
                      style: const TextStyle(fontSize: 14, color: dreamMint),
                    ),
                  ),
              ],
              onChanged: (quality) {
                if (quality != null &&
                    (quality != controller.settings.voiceQuality ||
                        controller.voiceQualityError != null)) {
                  controller.setVoiceQuality(quality);
                }
              },
            ),
          ),
        ],
      ),
      if (controller.isInRoom)
        Text(
          '当前发送 · $_outgoing',
          key: const Key('voice_current_rate'),
          style: const TextStyle(color: dreamMint, fontSize: 13, height: 1.6),
        ),
      const Text(
        '这里设置的是发送上限。实际码率随声音和网络变化，普通聊天推荐标准或高清，较高档位会增加流量。',
        style: TextStyle(color: starlight, fontSize: 13, height: 1.5),
      ),
      if (controller.voiceQualityError case final error?) _AudioWarning(error),
    ],
  );
}

class _MicrophoneGain extends StatelessWidget {
  const _MicrophoneGain(this.controller);
  final VoiceRoomController controller;

  @override
  Widget build(BuildContext context) {
    final gain = controller.settings.microphoneGainPercent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                '麦克风发送音量',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: gain == 100
                  ? null
                  : () => controller.setMicrophoneGainPercent(100),
              child: const Text('还原 100%'),
            ),
          ],
        ),
        Row(
          children: [
            Icon(
              gain == 0 ? Icons.volume_off_rounded : Icons.graphic_eq_rounded,
              color: gain == 0 ? starlight : dreamMint,
              size: 20,
            ),
            Expanded(
              child: Semantics(
                label: '麦克风发送音量',
                child: Slider(
                  key: const Key('microphone_gain'),
                  value: gain.toDouble(),
                  max: 200,
                  divisions: 200,
                  activeColor: dreamMint,
                  inactiveColor: nightLine,
                  semanticFormatterCallback: (v) => '${v.round()}%',
                  onChanged: (v) =>
                      controller.setMicrophoneGainPercent(v.round()),
                ),
              ),
            ),
            SizedBox(
              width: 56,
              child: Text(
                '$gain%',
                textAlign: TextAlign.end,
                style: TextStyle(
                  color: gain == 0 ? dreamCoral : dreamMint,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        Text(
          gain == 0
              ? '当前发送音量为零，队友听不到你的声音。'
              : '调整队友听到的音量（0–200%）。调得太高可能失真，也会放大环境声。',
          style: const TextStyle(color: starlight, fontSize: 13, height: 1.5),
        ),
        if (controller.microphoneGainError case final error?)
          _AudioWarning(error),
      ],
    );
  }
}

class _AudioWarning extends StatelessWidget {
  const _AudioWarning(this.message);
  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.info_outline_rounded, color: dreamCoral, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: dreamCoral,
                fontSize: 13,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _WindowsDevicePicker extends StatelessWidget {
  const _WindowsDevicePicker(this.controller, {required this.input});

  final VoiceRoomController controller;
  final bool input;

  @override
  Widget build(BuildContext context) {
    final devices = input ? controller.inputDevices : controller.outputDevices;
    final saved = input
        ? controller.settings.selectedInputDeviceId
        : controller.settings.selectedOutputDeviceId;
    final id = saved == 'default' ? '' : saved ?? '';
    final current = devices.where((d) => d.isDefault).firstOrNull?.label.trim();
    final follow = current == null || current.isEmpty
        ? '跟随系统'
        : '跟随系统 · $current';
    final choices = {
      for (final device in devices)
        if (device.id.isNotEmpty && device.id != 'default')
          device.id: device.label,
    };
    final missing = id.isNotEmpty && !choices.containsKey(id);
    final title = input ? '麦克风' : '输出设备';
    final select = input
        ? controller.selectInputDevice
        : controller.selectOutputDevice;

    // Select against the latest saved ID on every rebuild. A disconnected
    // fixed device must never silently turn into the first visible device.
    return InputDecorator(
      decoration: InputDecoration(
        labelText: input ? '输入设备（麦克风）' : '输出设备（耳机 / 扬声器）',
        prefixIcon: Icon(
          input ? Icons.mic_none_rounded : Icons.headphones_rounded,
        ),
        border: const OutlineInputBorder(),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: Key(input ? 'windows_input' : 'windows_output'),
          value: id,
          isDense: true,
          isExpanded: true,
          menuMaxHeight: 320,
          borderRadius: BorderRadius.circular(8),
          items: [
            DropdownMenuItem(
              value: '',
              child: Text(follow, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            if (missing)
              DropdownMenuItem(
                enabled: false,
                value: id,
                child: Text(
                  controller.audioDevices.isEmpty &&
                          controller.audioDeviceWarning == null
                      ? '固定设备 · 待加载'
                      : '固定的$title已离线',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: dreamCoral),
                ),
              ),
            for (final item in choices.entries)
              DropdownMenuItem(
                value: item.key,
                child: Text(
                  item.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (next) {
            if (next != null && next != id) select(next);
          },
        ),
      ),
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
