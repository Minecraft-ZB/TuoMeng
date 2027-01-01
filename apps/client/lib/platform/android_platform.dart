import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import 'platform_bridge.dart';
import 'update_preflight.dart';

/// Android 平台原生桥接完整实现。
///
/// 职责边界：
/// - 麦克风权限检查/请求、永久拒绝识别与跳系统设置页恢复；
/// - 语音通话前台保活服务（foregroundServiceType="microphone"）与常驻通知同步；
/// - 通信音频焦点（来电打断/恢复）、蓝牙/有线/听筒/扬声器路由枚举与切换；
/// - 已验签 APK 的 FileProvider 系统覆盖安装拉起（遵守系统确认，不静默安装）；
/// - `tuomeng://join` Deep Link 捕获与外链安全打开。
class AndroidPlatformBridge extends PlatformBridge
    implements UpdatePreflight, UpdateNetworkPolicy {
  AndroidPlatformBridge({
    String profileId = 'default',
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
    Future<Directory> Function()? supportDirectoryProvider,
  })  : _profileId = sanitizeProfileId(profileId),
        _methodChannel =
            methodChannel ?? const MethodChannel(PlatformChannelNames.methods),
        _eventChannel =
            eventChannel ?? const EventChannel(PlatformChannelNames.events),
        _supportDirectoryProvider =
            supportDirectoryProvider ?? getApplicationSupportDirectory;

  final String _profileId;
  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  final Future<Directory> Function() _supportDirectoryProvider;

  final StreamController<CallLifecycleEvent> _lifecycleController =
      StreamController<CallLifecycleEvent>.broadcast();
  final StreamController<PttKeyEvent> _pttController =
      StreamController<PttKeyEvent>.broadcast();
  final StreamController<TrayActionType> _trayController =
      StreamController<TrayActionType>.broadcast();

  StreamSubscription<dynamic>? _nativeEventSub;
  bool _disposed = false;

  @override
  Future<bool> isUpdateOnWifi() async =>
      await _methodChannel.invokeMethod<bool>('isUpdateOnWifi') ?? false;

  @override
  Future<int?> updateFreeBytes(String directory) =>
      _methodChannel.invokeMethod<int>('updateFreeBytes');

  @override
  Future<String?> prepareVerifiedInstaller(String path) async {
    final preparation = await _methodChannel.invokeMapMethod<Object?, Object?>(
      'prepareApk',
      <String, Object?>{'apkPath': path},
    );
    if (preparation?['ready'] == true) return null;
    return preparation?['message'] as String? ?? '请先允许安装更新，通话将保持连接。';
  }

  Future<bool> moveCallToBackground() async {
    try {
      return await _methodChannel.invokeMethod<bool>('moveCallToBackground') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool?> batteryUnrestricted() async {
    try {
      return await _methodChannel.invokeMethod<bool>('batteryUnrestricted');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<bool> openBackgroundSettings() async {
    try {
      return await _methodChannel.invokeMethod<bool>('openBackgroundSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  String get platformName => 'android';

  @override
  String get updatePlatformKey => 'android-universal';

  @override
  PlatformUpdateKind get supportedUpdateKind => PlatformUpdateKind.androidApk;

  @override
  String get profileId => _profileId;

  @override
  bool get supportsGlobalPtt => false;

  @override
  bool get supportsTray => false;

  @override
  bool get supportsAudioOutputRouteSwitch => true;

  @override
  bool get supportsExplicitAudioDeviceSelection => false;

  @override
  Stream<CallLifecycleEvent> get lifecycleEvents => _lifecycleController.stream;

  @override
  Stream<PttKeyEvent> get pttEvents => _pttController.stream;

  @override
  Stream<TrayActionType> get trayActions => _trayController.stream;

  /// 为不同麦克风权限状态提供面向中文用户的清晰指引文案。
  static String permissionGuidanceMessage(MicPermissionState state) {
    return switch (state) {
      MicPermissionState.granted => '麦克风权限已开启，可以正常语音通话',
      MicPermissionState.denied => '《托梦》需要麦克风权限才能发言，请点击重新授权',
      MicPermissionState.permanentlyDenied =>
        '麦克风权限已被永久拒绝，请前往系统应用设置页手动开启麦克风后返回',
      MicPermissionState.restricted => '当前系统策略限制了麦克风访问，请检查设备权限设置',
      MicPermissionState.unsupported => '当前设备不支持麦克风采集',
    };
  }

  @override
  Future<void> initialize() async {
    if (_disposed || _nativeEventSub != null) {
      return;
    }
    try {
      _nativeEventSub = _eventChannel.receiveBroadcastStream().listen(
        (dynamic raw) {
          if (raw is Map<Object?, Object?>) {
            final event = CallLifecycleEvent.tryFromMap(raw);
            if (event != null && !_lifecycleController.isClosed) {
              _lifecycleController.add(event);
            }
          }
        },
        onError: (_) {
          // 保持事件监听健壮，不因底层瞬时流异常中断通话状态。
        },
        cancelOnError: false,
      );
    } on MissingPluginException {
      // 非 Android 宿主或测试未挂接 EventChannel 时静默降级。
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    await _nativeEventSub?.cancel();
    _nativeEventSub = null;
    await _lifecycleController.close();
    await _pttController.close();
    await _trayController.close();
  }

  MicPermissionState _parsePermissionState(String? raw) {
    return switch (raw) {
      'granted' => MicPermissionState.granted,
      'permanentlyDenied' => MicPermissionState.permanentlyDenied,
      'restricted' => MicPermissionState.restricted,
      'unsupported' => MicPermissionState.unsupported,
      _ => MicPermissionState.denied,
    };
  }

  MicPermissionState _mapPermissionHandlerStatus(ph.PermissionStatus status) {
    if (status.isGranted || status.isLimited) {
      return MicPermissionState.granted;
    }
    if (status.isPermanentlyDenied) {
      return MicPermissionState.permanentlyDenied;
    }
    if (status.isRestricted) {
      return MicPermissionState.restricted;
    }
    return MicPermissionState.denied;
  }

  @override
  Future<MicPermissionState> checkMicrophonePermission() async {
    try {
      final raw = await _methodChannel
          .invokeMethod<String>('checkMicrophonePermission');
      if (raw != null) {
        return _parsePermissionState(raw);
      }
    } on MissingPluginException {
      try {
        final status = await ph.Permission.microphone.status;
        return _mapPermissionHandlerStatus(status);
      } on MissingPluginException {
        return MicPermissionState.denied;
      }
    } on PlatformException {
      return MicPermissionState.denied;
    }
    return MicPermissionState.denied;
  }

  @override
  Future<MicPermissionState> requestMicrophonePermission() async {
    try {
      final raw = await _methodChannel
          .invokeMethod<String>('requestMicrophonePermission');
      if (raw != null) {
        return _parsePermissionState(raw);
      }
    } on MissingPluginException {
      try {
        final status = await ph.Permission.microphone.request();
        return _mapPermissionHandlerStatus(status);
      } on MissingPluginException {
        return MicPermissionState.denied;
      }
    } on PlatformException {
      return MicPermissionState.denied;
    }
    return MicPermissionState.denied;
  }

  @override
  Future<bool> openAppSettings() async {
    try {
      final opened =
          await _methodChannel.invokeMethod<bool>('openAppSettings');
      return opened ?? false;
    } on MissingPluginException {
      try {
        return await ph.openAppSettings();
      } on MissingPluginException {
        return false;
      }
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> startCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {
    try {
      await _methodChannel.invokeMethod<bool>(
        'startCallBackgroundSession',
        config.toMap(),
      );
    } on MissingPluginException {
      // 原生通道不可用时安全跳过。
    } on PlatformException {
      // 例如无麦克风权限导致无法启动 microphone 前台服务时不阻断主流程。
    }
  }

  @override
  Future<void> updateCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {
    try {
      await _methodChannel.invokeMethod<bool>(
        'updateCallBackgroundSession',
        config.toMap(),
      );
    } on MissingPluginException {
      // 原生通道不可用时安全跳过。
    } on PlatformException {
      // 更新通知失败不中断正在进行的通话。
    }
  }

  @override
  Future<void> stopCallBackgroundSession() async {
    try {
      await _methodChannel.invokeMethod<bool>('stopCallBackgroundSession');
    } on MissingPluginException {
      // 原生通道不可用时安全跳过。
    } on PlatformException {
      // 停止失败不阻断离房流程。
    }
  }

  /// 查询当前 Android 前台语音保活服务是否处于运行状态。
  @override
  Future<bool> isBackgroundCallActive() async {
    try {
      final active =
          await _methodChannel.invokeMethod<bool>('isBackgroundCallActive');
      return active ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> resumeCallAudio() async {
    try {
      return await _methodChannel.invokeMethod<bool>('resumeCallAudio') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<List<PlatformAudioDevice>> listAudioDevices() async {
    try {
      final result =
          await _methodChannel.invokeMethod<List<dynamic>>('listAudioDevices');
      if (result == null) {
        return const <PlatformAudioDevice>[];
      }
      return result
          .whereType<Map<Object?, Object?>>()
          .map(PlatformAudioDevice.fromMap)
          .toList(growable: false);
    } on MissingPluginException {
      return const <PlatformAudioDevice>[];
    } on PlatformException {
      return const <PlatformAudioDevice>[];
    }
  }

  @override
  Future<AudioOutputRoute> getCurrentAudioOutputRoute() async {
    try {
      final raw = await _methodChannel
          .invokeMethod<String>('getCurrentAudioOutputRoute');
      if (raw == null || raw.isEmpty) {
        return AudioOutputRoute.unknown;
      }
      return AudioOutputRoute.values.firstWhere(
        (e) => e.name == raw,
        orElse: () => AudioOutputRoute.unknown,
      );
    } on MissingPluginException {
      return AudioOutputRoute.unknown;
    } on PlatformException {
      return AudioOutputRoute.unknown;
    }
  }

  @override
  Future<bool> setAudioOutputRoute(AudioOutputRoute route) async {
    if (route == AudioOutputRoute.desktopDefault ||
        route == AudioOutputRoute.unknown) {
      return false;
    }
    try {
      final ok = await _methodChannel.invokeMethod<bool>(
        'setAudioOutputRoute',
        <String, Object?>{'route': route.name},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> selectAudioInputDevice(String deviceId) async => false;

  @override
  Future<bool> selectAudioOutputDevice(String deviceId) async {
    final trimmed = deviceId.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    try {
      final ok = await _methodChannel.invokeMethod<bool>(
        'selectAudioOutputDevice',
        <String, Object?>{'deviceId': trimmed},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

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
  Future<String> getProfileStorageDirectory() async {
    final base = await _supportDirectoryProvider();
    final dir = Directory(p.join(base.path, 'profiles', _profileId));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  @override
  Future<PlatformUpdateTriggerResult> triggerPlatformUpdate(
    PlatformUpdateRequest request,
  ) async {
    if (request.kind != PlatformUpdateKind.androidApk) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: 'Android 端仅支持已验签 APK 覆盖安装',
      );
    }

    final apkPath = request.verifiedInstallerPath?.trim();
    if (apkPath == null || apkPath.isEmpty) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '缺少已校验的 APK 安装包路径',
      );
    }

    if (!apkPath.toLowerCase().endsWith('.apk')) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '更新文件格式无效，仅支持 .apk 安装包',
      );
    }

    try {
      final res = await _methodChannel.invokeMethod<Map<Object?, Object?>>(
        'installApk',
        <String, Object?>{'apkPath': apkPath},
      );
      if (res == null) {
        return const PlatformUpdateTriggerResult(
          launched: false,
          requiresAppExit: false,
          message: '系统安装器未返回有效状态，请稍后重试',
        );
      }
      final launched = res['launched'] == true;
      final needsPermission = res['needsInstallPermission'] == true;
      final message = (res['message'] ??
              (launched ? '已唤起系统安装器' : '无法启动系统安装器'))
          .toString();
      return PlatformUpdateTriggerResult(
        launched: launched,
        requiresAppExit: false,
        needsInstallPermission: needsPermission,
        message: message,
      );
    } on MissingPluginException {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: 'Android 原生 APK 安装通道尚未就绪',
      );
    } on PlatformException catch (e) {
      return PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: e.message?.isNotEmpty == true
            ? e.message!
            : '拉起系统安装器失败，请稍后重试',
      );
    }
  }

  @override
  Future<bool> openExternalUrl(String url) async {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    try {
      final ok = await _methodChannel.invokeMethod<bool>(
        'openExternalUrl',
        <String, Object?>{'url': trimmed},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 读取通过 `tuomeng://join?...` 拉起应用时捕获的初始邀请链接。
  Future<String?> getInitialDeepLink() async {
    try {
      return await _methodChannel.invokeMethod<String>('getInitialDeepLink');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 读取并清空待处理的 `tuomeng://join?...` 邀请链接。
  Future<String?> consumePendingDeepLink() async {
    try {
      return await _methodChannel
          .invokeMethod<String>('consumePendingDeepLink');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
