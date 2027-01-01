import 'dart:async';

/// MethodChannel / EventChannel 契约常量（Android Kotlin / iOS Swift 原生层统一遵循）。
abstract final class PlatformChannelNames {
  static const String methods = 'io.github.minecraftzb.tuomeng/platform';
  static const String events = 'io.github.minecraftzb.tuomeng/platform_events';
}

/// 麦克风权限状态。
enum MicPermissionState {
  granted,
  denied,
  permanentlyDenied,
  restricted,
  unsupported,
}

/// 音频输出路由类型（移动端听筒/扬声器/蓝牙/有线耳机，桌面端默认）。
enum AudioOutputRoute {
  earpiece,
  speaker,
  bluetooth,
  wiredHeadset,
  desktopDefault,
  unknown,
}

/// 音频设备方向。
enum AudioDeviceKind {
  input,
  output,
}

/// 平台音频设备描述。
class PlatformAudioDevice {
  const PlatformAudioDevice({
    required this.id,
    required this.label,
    required this.kind,
    this.route = AudioOutputRoute.unknown,
    this.isDefault = false,
    this.isActive = false,
  });

  final String id;
  final String label;
  final AudioDeviceKind kind;
  final AudioOutputRoute route;
  final bool isDefault;
  final bool isActive;

  PlatformAudioDevice copyWith({
    String? id,
    String? label,
    AudioDeviceKind? kind,
    AudioOutputRoute? route,
    bool? isDefault,
    bool? isActive,
  }) {
    return PlatformAudioDevice(
      id: id ?? this.id,
      label: label ?? this.label,
      kind: kind ?? this.kind,
      route: route ?? this.route,
      isDefault: isDefault ?? this.isDefault,
      isActive: isActive ?? this.isActive,
    );
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'kind': kind.name,
        'route': route.name,
        'isDefault': isDefault,
        'isActive': isActive,
      };

  static PlatformAudioDevice fromMap(Map<Object?, Object?> map) {
    final kindRaw = (map['kind'] ?? 'output').toString();
    final routeRaw = (map['route'] ?? 'unknown').toString();
    return PlatformAudioDevice(
      id: (map['id'] ?? '').toString(),
      label: (map['label'] ?? '默认设备').toString(),
      kind: AudioDeviceKind.values.firstWhere(
        (e) => e.name == kindRaw,
        orElse: () => AudioDeviceKind.output,
      ),
      route: AudioOutputRoute.values.firstWhere(
        (e) => e.name == routeRaw,
        orElse: () => AudioOutputRoute.unknown,
      ),
      isDefault: map['isDefault'] == true,
      isActive: map['isActive'] == true,
    );
  }
}

/// 通话后台保活与系统通知配置。
class CallSessionNotificationConfig {
  const CallSessionNotificationConfig({
    required this.roomName,
    required this.statusText,
    required this.isMuted,
    required this.isDeafened,
    this.memberCount = 1,
  });

  final String roomName;
  final String statusText;
  final bool isMuted;
  final bool isDeafened;
  final int memberCount;

  Map<String, Object?> toMap() => {
        'roomName': roomName,
        'statusText': statusText,
        'isMuted': isMuted,
        'isDeafened': isDeafened,
        'memberCount': memberCount,
      };
}

/// 通话后台/中断/设备路由生命周期事件类型。
enum CallLifecycleEventType {
  mediaPlaybackBegan,
  mediaPlaybackEnded,
  audioInterruptionBegan,
  audioInterruptionEnded,
  phoneCallStarted,
  phoneCallEnded,
  audioRouteChanged,
  audioDeviceLost,
  notificationToggleMute,
  notificationToggleDeafen,
  notificationLeaveRoom,
  appEnteredBackground,
  appResumed,
}

/// 平台生命周期事件载荷。
///
/// 安全约束：收到 `audioInterruptionEnded`、`phoneCallEnded`、`audioRouteChanged`
/// 或网络重连时，如果用户曾手动静音，应用核心层**绝不允许自动开麦**。
class CallLifecycleEvent {
  const CallLifecycleEvent({
    required this.type,
    required this.timestamp,
    this.reason,
    this.shouldResumeAudio = true,
    this.activeRoute,
  });

  final CallLifecycleEventType type;
  final DateTime timestamp;
  final String? reason;
  final bool shouldResumeAudio;
  final AudioOutputRoute? activeRoute;

  static CallLifecycleEvent? tryFromMap(Map<Object?, Object?> map) {
    final typeRaw = map['type']?.toString();
    if (typeRaw == null) {
      return null;
    }
    final matched = CallLifecycleEventType.values.where((e) => e.name == typeRaw);
    if (matched.isEmpty) {
      return null;
    }
    final routeRaw = map['activeRoute']?.toString();
    AudioOutputRoute? route;
    if (routeRaw != null && routeRaw.isNotEmpty) {
      route = AudioOutputRoute.values.firstWhere(
        (e) => e.name == routeRaw,
        orElse: () => AudioOutputRoute.unknown,
      );
    }
    final tsMs = map['timestampMs'];
    final timestamp = tsMs is int
        ? DateTime.fromMillisecondsSinceEpoch(tsMs)
        : DateTime.now();
    return CallLifecycleEvent(
      type: matched.first,
      timestamp: timestamp,
      reason: map['reason']?.toString(),
      shouldResumeAudio: map['shouldResumeAudio'] != false,
      activeRoute: route,
    );
  }
}

/// Windows 全局按键说话（PTT）绑定键位。
class PttKeyBinding {
  const PttKeyBinding({
    required this.virtualKeyCode,
    required this.displayName,
    this.modifiers=0,
  });

  final int virtualKeyCode;
  final String displayName;
  static const ctrl=1, shift=2, alt=4;
  final int modifiers;

  bool get conflictsWithCallShortcut => modifiers==(ctrl|shift) &&
    const {0x4d,0x44,0x4f,0x4c}.contains(virtualKeyCode);

  bool matches(bool Function(int vk) isDown) =>
    isDown(virtualKeyCode) &&
    (modifiers&ctrl==0||isDown(0x11)) &&
    (modifiers&shift==0||isDown(0x10)) &&
    (modifiers&alt==0||isDown(0x12));

  /// 常见游戏开黑 PTT 热键预设（键盘 + 鼠标侧键）。
  static const List<PttKeyBinding> presets = <PttKeyBinding>[
    PttKeyBinding(virtualKeyCode: 0x05, displayName: '鼠标侧键 1 (XButton1)'),
    PttKeyBinding(virtualKeyCode: 0x06, displayName: '鼠标侧键 2 (XButton2)'),
    PttKeyBinding(virtualKeyCode: 0xA4, displayName: '左 Alt'),
    PttKeyBinding(virtualKeyCode: 0xA5, displayName: '右 Alt'),
    PttKeyBinding(virtualKeyCode: 0xA2, displayName: '左 Ctrl'),
    PttKeyBinding(virtualKeyCode: 0x14, displayName: 'CapsLock'),
    PttKeyBinding(virtualKeyCode: 0x56, displayName: 'V 键'),
    PttKeyBinding(virtualKeyCode: 0xC0, displayName: '波浪键 (~ / `)'),
    PttKeyBinding(virtualKeyCode: 0x77, displayName: 'F8'),
  ];

  static const PttKeyBinding defaultBinding = PttKeyBinding(
    virtualKeyCode: 0x56,
    displayName: 'V 键',
  );

  static PttKeyBinding fromVirtualKeyCode(int vkCode,{int modifiers=0}) {
    modifiers&=ctrl|shift|alt;
    if(modifiers!=0){
      final key=fromVirtualKeyCode(vkCode);
      return PttKeyBinding(virtualKeyCode:vkCode,modifiers:modifiers,
        displayName:[
          if(modifiers&ctrl!=0)'Ctrl',
          if(modifiers&shift!=0)'Shift',
          if(modifiers&alt!=0)'Alt',
          key.displayName,
        ].join(' + '));
    }
    for (final preset in presets) {
      if (preset.virtualKeyCode == vkCode) {
        return preset;
      }
    }
    return PttKeyBinding(
      virtualKeyCode: vkCode,
      displayName: switch (vkCode) {
        >=0x41 && <=0x5A || >=0x30 && <=0x39 => '${String.fromCharCode(vkCode)} 键',
        >=0x70 && <=0x87 => 'F${vkCode-0x6f}',
        >=0x60 && <=0x69 => '小键盘 ${vkCode-0x60}',
        0x20=>'空格', 0x04=>'鼠标中键',0xA3=>'右 Ctrl',0xA0=>'左 Shift',0xA1=>'右 Shift',
        0x25=>'←',0x26=>'↑',0x27=>'→',0x28=>'↓',
        _=>'VK 0x${vkCode.toRadixString(16).toUpperCase()}',
      },
    );
  }
}

/// Windows 全局 PTT 按键状态事件。
class PttKeyEvent {
  const PttKeyEvent({
    required this.pressed,
    required this.virtualKeyCode,
    required this.timestamp,
    this.isErrorSafeMute = false,
    this.errorMessage,
  });

  final bool pressed;
  final int virtualKeyCode;
  final DateTime timestamp;
  final bool isErrorSafeMute;
  final String? errorMessage;
}

/// 系统托盘菜单动作。
enum TrayActionType {
  showWindow,
  toggleMute,
  toggleDeafen,
  quitApp,
}

/// 平台更新安装方式。
enum PlatformUpdateKind {
  windowsInnoInstaller,
  androidApk,
  iosTestFlight,
  unsupported,
}

/// 平台原生更新触发请求。
class PlatformUpdateRequest {
  const PlatformUpdateRequest({
    required this.kind,
    required this.version,
    required this.buildNumber,
    this.verifiedInstallerPath,
    this.testFlightUrl,
    this.silent = false,
  });

  final PlatformUpdateKind kind;
  final String version;
  final int buildNumber;

  /// 仅允许传入已通过 Ed25519 + SHA-256 双重校验的本地安装包路径。
  final String? verifiedInstallerPath;

  /// iOS TestFlight 分发链接（可为空，为空时展示 TestFlight 手动更新指引）。
  final String? testFlightUrl;

  /// Windows Inno Setup 是否使用 `/SILENT` 参数平滑覆盖安装。
  final bool silent;
}

/// 平台更新触发结果。
class PlatformUpdateTriggerResult {
  const PlatformUpdateTriggerResult({
    required this.launched,
    required this.requiresAppExit,
    required this.message,
    this.needsInstallPermission = false,
  });

  final bool launched;
  final bool requiresAppExit;
  final String message;
  final bool needsInstallPermission;
}

/// 规范化 `--profile=<name>`，避免路径穿越或非法字符。
String sanitizeProfileId(String? raw) {
  final trimmed = (raw ?? '').trim();
  if (trimmed.isEmpty) {
    return 'default';
  }
  final cleaned = trimmed.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'default';
  }
  return cleaned.length > 32 ? cleaned.substring(0, 32) : cleaned;
}

/// 三端统一平台抽象桥接契约（已冻结）。
///
/// - `lib/platform/windows_platform.dart`：`flutter-win-dev` 维护
/// - `lib/platform/android_platform.dart`：`android-dev` 维护
/// - `lib/platform/ios_platform.dart`：`ios-dev` 维护
abstract class PlatformBridge {
  Future<void> finishTrayQuit() async {}
  /// 平台标识：`windows` / `android` / `ios` / `other`。
  String get platformName;

  /// 与 `docs/protocol-v1.md` 第 4 节一致的更新清单平台键：
  /// `windows-x64` / `android-universal` / `ios`。
  String get updatePlatformKey;

  /// 平台支持的更新触发方式。
  PlatformUpdateKind get supportedUpdateKind;

  /// 当前运行实例的多身份 profile 名称（默认 `default`）。
  String get profileId;

  /// 面向 SharedPreferences 的 profile 前缀（非 default 时自动隔离）。
  String get preferencesKeyPrefix =>
      profileId == 'default' ? '' : 'profile_${profileId}_';

  /// 是否支持后台全局按键说话（PTT）。
  bool get supportsGlobalPtt;

  /// 是否支持系统托盘。
  bool get supportsTray;

  /// 是否支持移动端输出路由切换（蓝牙/听筒/扬声器）。
  bool get supportsAudioOutputRouteSwitch;

  /// 是否支持显式枚举并切换输入/输出音频设备。
  bool get supportsExplicitAudioDeviceSelection;

  /// 通话后台生命周期、来电与音频中断事件流。
  Stream<CallLifecycleEvent> get lifecycleEvents;

  /// Windows 全局 PTT 按键监听流（非 Windows 平台返回空广播流）。
  Stream<PttKeyEvent> get pttEvents;

  /// 系统托盘菜单动作流（非桌面平台返回空广播流）。
  Stream<TrayActionType> get trayActions;

  /// 初始化平台桥接。
  Future<void> initialize();

  /// 释放资源与订阅。
  Future<void> dispose();

  /// 检查麦克风权限状态（不弹窗）。
  Future<MicPermissionState> checkMicrophonePermission();

  /// 请求麦克风权限（可弹窗）。
  Future<MicPermissionState> requestMicrophonePermission();

  /// 当麦克风权限被永久拒绝时，引导跳转系统应用设置页。
  Future<bool> openAppSettings();

  /// 启动通话后台保活（Android 前台服务+常驻通知 / iOS AVAudioSession / Windows 托盘状态）。
  Future<void> startCallBackgroundSession(CallSessionNotificationConfig config);

  /// 更新通话后台保活通知或托盘状态。
  Future<void> updateCallBackgroundSession(CallSessionNotificationConfig config);

  /// 停止通话后台保活。
  Future<void> stopCallBackgroundSession();

  /// Null for platforms without an Android microphone foreground service.
  Future<bool?> isBackgroundCallActive() async => null;

  /// User-initiated request. Only an interruption-ended event restores audio.
  Future<bool> resumeCallAudio() async => false;

  /// 列出可用音频输入/输出设备。
  Future<List<PlatformAudioDevice>> listAudioDevices();

  /// 获取当前音频输出路由。
  Future<AudioOutputRoute> getCurrentAudioOutputRoute();

  /// 切换移动端输出路由（蓝牙/听筒/扬声器）。
  Future<bool> setAudioOutputRoute(AudioOutputRoute route);

  /// 切换音频输入设备（桌面端或支持多麦克风切换的设备）。
  Future<bool> selectAudioInputDevice(String deviceId);

  /// 切换音频输出设备（桌面端或支持多输出切换的设备）。
  Future<bool> selectAudioOutputDevice(String deviceId);

  /// 配置并启停 Windows 全局按键说话监听。
  Future<void> configureGlobalPtt({
    required bool enabled,
    required PttKeyBinding binding,
  });

  /// 初始化桌面窗口标题与关闭行为（移动端为 no-op）。
  Future<void> initializeDesktopWindow({required String title});

  /// 同步系统托盘图标提示与右键菜单状态（移动端为 no-op）。
  Future<void> syncTrayState({
    required bool inRoom,
    required bool isMuted,
    required bool isDeafened,
    String? roomName,
  });

  /// 返回按 `--profile=<name>` 隔离的本地数据目录路径（配置/更新缓存等）。
  Future<String> getProfileStorageDirectory();

  /// 触发平台原生更新安装流程。
  /// - Windows：校验后的 Inno Setup `.exe` 拉起
  /// - Android：校验后的 APK 触发系统覆盖安装（FileProvider）
  /// - iOS：跳转 TestFlight 链接或展示引导文案
  Future<PlatformUpdateTriggerResult> triggerPlatformUpdate(
    PlatformUpdateRequest request,
  );

  /// 调用系统默认方式打开外部链接（如 TestFlight 或项目主页）。
  Future<bool> openExternalUrl(String url);
}

/// 测试与非目标平台的兜底实现。
class FallbackPlatformBridge extends PlatformBridge {
  FallbackPlatformBridge({String profileId = 'default'})
      : _profileId = sanitizeProfileId(profileId);

  final String _profileId;
  final StreamController<CallLifecycleEvent> _lifecycleController =
      StreamController<CallLifecycleEvent>.broadcast();
  final StreamController<PttKeyEvent> _pttController =
      StreamController<PttKeyEvent>.broadcast();
  final StreamController<TrayActionType> _trayController =
      StreamController<TrayActionType>.broadcast();

  @override
  String get platformName => 'other';

  @override
  String get updatePlatformKey => 'windows-x64';

  @override
  PlatformUpdateKind get supportedUpdateKind => PlatformUpdateKind.unsupported;

  @override
  String get profileId => _profileId;

  @override
  bool get supportsGlobalPtt => false;

  @override
  bool get supportsTray => false;

  @override
  bool get supportsAudioOutputRouteSwitch => false;

  @override
  bool get supportsExplicitAudioDeviceSelection => false;

  @override
  Stream<CallLifecycleEvent> get lifecycleEvents => _lifecycleController.stream;

  @override
  Stream<PttKeyEvent> get pttEvents => _pttController.stream;

  @override
  Stream<TrayActionType> get trayActions => _trayController.stream;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {
    await _lifecycleController.close();
    await _pttController.close();
    await _trayController.close();
  }

  @override
  Future<MicPermissionState> checkMicrophonePermission() async =>
      MicPermissionState.granted;

  @override
  Future<MicPermissionState> requestMicrophonePermission() async =>
      MicPermissionState.granted;

  @override
  Future<bool> openAppSettings() async => false;

  @override
  Future<void> startCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {}

  @override
  Future<void> updateCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {}

  @override
  Future<void> stopCallBackgroundSession() async {}

  @override
  Future<List<PlatformAudioDevice>> listAudioDevices() async =>
      const <PlatformAudioDevice>[];

  @override
  Future<AudioOutputRoute> getCurrentAudioOutputRoute() async =>
      AudioOutputRoute.desktopDefault;

  @override
  Future<bool> setAudioOutputRoute(AudioOutputRoute route) async => false;

  @override
  Future<bool> selectAudioInputDevice(String deviceId) async => false;

  @override
  Future<bool> selectAudioOutputDevice(String deviceId) async => false;

  @override
  Future<void> configureGlobalPtt({
    required bool enabled,
    required PttKeyBinding binding,
  }) async {}

  @override
  Future<void> initializeDesktopWindow({required String title}) async {}

  @override
  Future<void> syncTrayState({
    required bool inRoom,
    required bool isMuted,
    required bool isDeafened,
    String? roomName,
  }) async {}

  @override
  Future<String> getProfileStorageDirectory() async => '.tuomeng_$_profileId';

  @override
  Future<PlatformUpdateTriggerResult> triggerPlatformUpdate(
    PlatformUpdateRequest request,
  ) async {
    return const PlatformUpdateTriggerResult(
      launched: false,
      requiresAppExit: false,
      message: '当前平台暂不支持自动安装更新',
    );
  }

  @override
  Future<bool> openExternalUrl(String url) async => false;
}
