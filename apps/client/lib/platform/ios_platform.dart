import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import 'platform_bridge.dart';

/// iOS 平台桥接完整实现（对接 `ios/Runner/TuoMengAudioPlugin.swift`）。
///
/// 覆盖能力：
/// - 麦克风权限检查、请求（兼容 iOS 13~16 `AVAudioSession` 与 iOS 17+ `AVAudioApplication`）
///   及拒绝后跳转系统应用设置页；
/// - 后台语音通话 `AVAudioSession`（`.playAndRecord` + `.voiceChat` + 蓝牙/与其他音频混音）启停与释放；
/// - 扬声器 / 听筒 / 蓝牙 / 有线耳机路由枚举与切换；
/// - 系统来电/闹钟/Siri 中断恢复与音频路由变化 EventChannel 实时事件流；
/// - 合规的 TestFlight 更新引导（绝不下载或替换本地可执行文件）。
class IosPlatformBridge extends PlatformBridge {
  IosPlatformBridge({
    String profileId = 'default',
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
    Future<String> Function()? storageBaseDirectoryProvider,
  })  : _profileId = sanitizeProfileId(profileId),
        _methodChannel = methodChannel ?? _defaultMethodChannel,
        _eventChannel = eventChannel ?? _defaultEventChannel,
        _storageBaseDirectoryProvider = storageBaseDirectoryProvider;

  static const MethodChannel _defaultMethodChannel =
      MethodChannel(PlatformChannelNames.methods);
  static const EventChannel _defaultEventChannel =
      EventChannel(PlatformChannelNames.events);

  static const Set<String> _allowedExternalSchemes = <String>{
    'https',
    'http',
    'itms-beta',
    'tuomeng',
  };

  final String _profileId;
  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  final Future<String> Function()? _storageBaseDirectoryProvider;

  final StreamController<CallLifecycleEvent> _lifecycleController =
      StreamController<CallLifecycleEvent>.broadcast();
  final StreamController<PttKeyEvent> _pttController =
      StreamController<PttKeyEvent>.broadcast();
  final StreamController<TrayActionType> _trayController =
      StreamController<TrayActionType>.broadcast();

  StreamSubscription<dynamic>? _nativeEventSub;
  bool _disposed = false;
  bool _callSessionActive = false;

  /// 当前是否处于活跃后台通话会话（便于测试与状态检查）。
  bool get isCallSessionActive => _callSessionActive;

  @override
  String get platformName => 'ios';

  @override
  String get updatePlatformKey => 'ios';

  @override
  PlatformUpdateKind get supportedUpdateKind => PlatformUpdateKind.iosTestFlight;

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

  @override
  Future<void> initialize() async {
    if (_disposed) {
      return;
    }
    _nativeEventSub ??= _eventChannel.receiveBroadcastStream().listen(
      (dynamic raw) {
        if (raw is Map<Object?, Object?>) {
          final event = CallLifecycleEvent.tryFromMap(raw);
          if (event != null && !_lifecycleController.isClosed) {
            _lifecycleController.add(event);
          }
        }
      },
      onError: (_) {
        // 原生事件通道异常不崩溃客户端。
      },
    );
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await _nativeEventSub?.cancel();
    _nativeEventSub = null;
    if (!_lifecycleController.isClosed) {
      await _lifecycleController.close();
    }
    if (!_pttController.isClosed) {
      await _pttController.close();
    }
    if (!_trayController.isClosed) {
      await _trayController.close();
    }
  }

  static MicPermissionState _parsePermissionState(String? raw) {
    if (raw == null || raw.isEmpty) {
      return MicPermissionState.denied;
    }
    return MicPermissionState.values.firstWhere(
      (e) => e.name == raw,
      orElse: () => MicPermissionState.denied,
    );
  }

  static MicPermissionState _mapHandlerPermission(ph.PermissionStatus status) {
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
      return _parsePermissionState(raw);
    } on MissingPluginException {
      try {
        final status = await ph.Permission.microphone.status;
        return _mapHandlerPermission(status);
      } on MissingPluginException {
        return MicPermissionState.unsupported;
      }
    } on PlatformException {
      return MicPermissionState.denied;
    }
  }

  @override
  Future<MicPermissionState> requestMicrophonePermission() async {
    try {
      final raw = await _methodChannel
          .invokeMethod<String>('requestMicrophonePermission');
      return _parsePermissionState(raw);
    } on MissingPluginException {
      try {
        final status = await ph.Permission.microphone.request();
        return _mapHandlerPermission(status);
      } on MissingPluginException {
        return MicPermissionState.unsupported;
      }
    } on PlatformException {
      return MicPermissionState.denied;
    }
  }

  @override
  Future<bool> openAppSettings() async {
    try {
      final opened = await _methodChannel.invokeMethod<bool>('openAppSettings');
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
      await _methodChannel.invokeMethod<void>(
        'startCallBackgroundSession',
        config.toMap(),
      );
      _callSessionActive = true;
    } on MissingPluginException {
      // 无原生插件环境（如非 iOS 单测宿主）安全降级。
    } on PlatformException {
      // 音频会话单次配置异常不阻断房间状态机，由上层提示与重试。
    }
  }

  @override
  Future<void> updateCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {
    try {
      await _methodChannel.invokeMethod<void>(
        'updateCallBackgroundSession',
        config.toMap(),
      );
    } on MissingPluginException {
      // 安全降级。
    } on PlatformException {
      // 安全降级。
    }
  }

  @override
  Future<void> stopCallBackgroundSession() async {
    _callSessionActive = false;
    try {
      await _methodChannel.invokeMethod<void>('stopCallBackgroundSession');
    } on MissingPluginException {
      // 安全降级。
    } on PlatformException {
      // 离房归还音频焦点失败不应阻碍退出房间流程。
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
      if (raw == null) {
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
  Future<bool> selectAudioInputDevice(String deviceId) async {
    final trimmed = deviceId.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    try {
      final ok = await _methodChannel.invokeMethod<bool>(
        'selectAudioInputDevice',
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
    final basePath = _storageBaseDirectoryProvider != null
        ? await _storageBaseDirectoryProvider()
        : (await getApplicationSupportDirectory()).path;
    final dir = Directory(p.join(basePath, 'profiles', _profileId));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  /// 校验是否为合法的 Apple TestFlight 链接（`https://testflight.apple.com/...` 或 `itms-beta://...`）。
  static bool isValidTestFlightUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) {
      return false;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'itms-beta') {
      return uri.host.isNotEmpty || uri.path.isNotEmpty;
    }
    if (scheme == 'https') {
      return uri.host.toLowerCase() == 'testflight.apple.com';
    }
    return false;
  }

  /// iOS 合规更新触发：严格遵循苹果审核与安全规则，**绝不下载或自替换二进制**。
  ///
  /// - 配置了合法 TestFlight 链接时，调用系统打开 TestFlight；
  /// - 未配置链接或链接无效时，返回清晰的 TestFlight 手动更新指引，绝不尝试安装本地文件。
  @override
  Future<PlatformUpdateTriggerResult> triggerPlatformUpdate(
    PlatformUpdateRequest request,
  ) async {
    final url = request.testFlightUrl?.trim() ?? '';
    if (url.isEmpty) {
      return PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message:
            '发现 iOS 新版本 ${request.version}（+${request.buildNumber}）。iOS 统一通过 TestFlight 分发与更新，请打开 TestFlight App 获取最新版。',
      );
    }

    if (!isValidTestFlightUrl(url)) {
      return PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message:
            '已拦截非 TestFlight 更新链接（iOS 禁止自下载覆盖安装），请手动打开 TestFlight App 更新《托梦》至 ${request.version}（+${request.buildNumber}）。',
      );
    }

    final opened = await openExternalUrl(url);
    return PlatformUpdateTriggerResult(
      launched: opened,
      requiresAppExit: false,
      message: opened
          ? '已打开 TestFlight，请在 TestFlight 中更新《托梦》至 ${request.version}（+${request.buildNumber}）。'
          : '未能打开 TestFlight 链接，请手动打开 TestFlight App 更新《托梦》至 ${request.version}（+${request.buildNumber}）。',
    );
  }

  @override
  Future<bool> openExternalUrl(String url) async {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !uri.hasScheme ||
        !_allowedExternalSchemes.contains(uri.scheme.toLowerCase())) {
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
}
