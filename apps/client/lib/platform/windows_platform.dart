import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:win32/win32.dart' as win32;
import 'package:window_manager/window_manager.dart';

import 'platform_bridge.dart';
import '../core/diagnostics.dart';
import 'windows_shell.dart';
import 'update_preflight.dart';
import 'windows_audio.dart';
import 'windows_game_tools.dart';

/// 抽象的键位状态读取函数类型（默认使用 `win32.GetAsyncKeyState`，测试中可注入模拟函数）。
typedef AsyncKeyStateReader = int Function(int virtualKeyCode);

/// Windows 桌面端完整平台桥接实现：
/// - 窗口标题固定为 `托梦`，支持最小化到系统托盘常驻与右键快捷静音/闭耳/退出；
/// - 基于 `win32` (`GetAsyncKeyState` 只读轮询，无低级钩子注入、不吞游戏键、普通权限运行) 实现全局按键说话（含键盘与鼠标侧键 `VK_XBUTTON1/VK_XBUTTON2`）；
/// - 接入 `Hardware.instance` 枚举/切换输入输出音频设备，并监听热插拔与设备丢失安全静音；
/// - 支持按 `--profile=<name>` 隔离本地目录；
/// - 支持验签后启动 Inno Setup 安装器覆盖升级。
class WindowsPlatformBridge extends PlatformBridge
    with WindowListener, TrayListener
    implements WindowsAudioControls, UpdatePreflight {
  WindowsPlatformBridge({
    String profileId = 'default',
    AsyncKeyStateReader? keyStateReader,
    Duration pttPollInterval = const Duration(milliseconds: 20),
    bool enableNativeDesktopChrome = true,
  })  : _profileId = sanitizeProfileId(profileId),
        _keyStateReader = keyStateReader ?? _defaultWin32KeyStateReader,
        _pttPollInterval = pttPollInterval,
        _enableNativeDesktopChrome = enableNativeDesktopChrome;

  static int _defaultWin32KeyStateReader(int virtualKeyCode) {
    if (!Platform.isWindows) {
      return 0;
    }
    return win32.GetAsyncKeyState(virtualKeyCode);
  }

  final String _profileId;
  late final WindowsShell shell = WindowsShell(_profileId);
  bool _quitting = false;

  @override
  Future<int?> updateFreeBytes(String directory) => shell.freeBytes(directory);

  @override
  Future<String?> prepareVerifiedInstaller(String path) async =>
      await File(path).exists() ? null : '安装包已移动，请重新下载。';
  final AsyncKeyStateReader _keyStateReader;
  final Duration _pttPollInterval;
  final bool _enableNativeDesktopChrome;

  final StreamController<CallLifecycleEvent> _lifecycleController =
      StreamController<CallLifecycleEvent>.broadcast();
  final StreamController<PttKeyEvent> _pttController =
      StreamController<PttKeyEvent>.broadcast();
  final StreamController<TrayActionType> _trayController =
      StreamController<TrayActionType>.broadcast();

  StreamSubscription<List<lk.MediaDevice>>? _deviceChangeSub;
  Timer? _pttPollTimer;
  PttKeyBinding _pttBinding = PttKeyBinding.defaultBinding;
  bool _pttEnabled = false;
  bool _pttLastPressed = false;
  bool _windowReady = false;
  bool _trayReady = false;
  String? _selectedInputDeviceId;
  String? _selectedOutputDeviceId;
  late final _monitor = WindowsAudioMonitor(_notifyAudioRoute);

  @override
  void watchDefaultDevices(bool enabled) {
    if (Platform.isWindows) _monitor.watch(enabled);
  }

  @override
  Future<bool> setMicrophoneGain(int percent) => _monitor.setGain(percent);

  void _notifyAudioRoute() {
    if (_lifecycleController.isClosed) return;
    _lifecycleController.add(
      CallLifecycleEvent(
        type: CallLifecycleEventType.audioRouteChanged,
        timestamp: DateTime.now(),
        reason: '检测到 Windows 音频设备变化',
        activeRoute: AudioOutputRoute.desktopDefault,
      ),
    );
  }

  @override
  String get platformName => 'windows';

  @override
  String get updatePlatformKey => 'windows-x64';

  @override
  PlatformUpdateKind get supportedUpdateKind =>
      PlatformUpdateKind.windowsInnoInstaller;

  @override
  String get profileId => _profileId;

  @override
  bool get supportsGlobalPtt => true;

  @override
  bool get supportsTray => true;

  @override
  bool get supportsAudioOutputRouteSwitch => false;

  @override
  bool get supportsExplicitAudioDeviceSelection => true;

  @override
  Stream<CallLifecycleEvent> get lifecycleEvents => _lifecycleController.stream;

  @override
  Stream<PttKeyEvent> get pttEvents => _pttController.stream;

  @override
  Stream<TrayActionType> get trayActions => _trayController.stream;

  @override
  Future<void> initialize() async {}

  // Even accessing Hardware.instance to subscribe starts WebRTC device
  // enumeration. Wait until the user requests devices or joins voice.
  void _listenForAudioDeviceChanges() {
    _deviceChangeSub ??= lk.Hardware.instance.onDeviceChange.stream.listen(
      (devices) {
        final inputStillExists = _selectedInputDeviceId == null ||
            devices.any(
              (d) =>
                  d.kind == 'audioinput' &&
                  d.deviceId == _selectedInputDeviceId,
            );
        if (!inputStillExists && !_lifecycleController.isClosed) {
          _selectedInputDeviceId = null;
          _lifecycleController.add(
            CallLifecycleEvent(
              type: CallLifecycleEventType.audioDeviceLost,
              timestamp: DateTime.now(),
              reason: '当前选中的麦克风设备已断开，已自动安全静音',
            ),
          );
          return;
        }
        _notifyAudioRoute();
      },
      onError: (_) {},
    );
  }

  @override
  Future<void> initializeDesktopWindow({required String title}) async {
    if (!_enableNativeDesktopChrome || !Platform.isWindows) {
      return;
    }
    try {
      await windowManager.ensureInitialized();
      await shell.attach().catchError((Object _) {});
      windowManager.addListener(this);
      final displayTitle =
          _profileId == 'default' ? title : '$title [$_profileId]';
      // Windows 已按鼠标所在屏幕的实际工作区定位。再次居中会把另一屏的
      // 缩放比例应用到桌面坐标，导致窗口在左侧或上方的屏幕上越界。
      const options = WindowOptions(
        minimumSize: Size(680, 460),
        titleBarStyle: TitleBarStyle.hidden,
        windowButtonVisibility: false,
        backgroundColor: Color(0xFF181920),
        title: '托梦',
      );
      await windowManager.waitUntilReadyToShow(options, () async {
        await windowManager.setTitle(displayTitle);
        await windowManager.setPreventClose(true);
        await windowManager.show();
        await windowManager.focus();
      });
      _windowReady = true;
    } catch (_) {
      _windowReady = false;
    }

    await _initTray();
  }

  Future<void> _initTray() async {
    if (!_enableNativeDesktopChrome || !Platform.isWindows || _trayReady) {
      return;
    }
    try {
      trayManager.addListener(this);
      await trayManager.setIcon('assets/icons/app_icon.ico');
      await trayManager.setToolTip('托梦 - 空闲');
      _trayReady = true;
      await syncTrayState(
        inRoom: false,
        isMuted: false,
        isDeafened: false,
      );
    } catch (_) {
      _trayReady = false;
    }
  }

  @override
  Future<void> syncTrayState({
    required bool inRoom,
    required bool isMuted,
    required bool isDeafened,
    String? roomName,
  }) async {
    if (!_trayReady || !Platform.isWindows) {
      return;
    }
    final statusSuffix = !inRoom
        ? '空闲'
        : isDeafened
            ? '通话中 (${roomName ?? '房间'}) · 已闭耳'
            : isMuted
                ? '通话中 (${roomName ?? '房间'}) · 已静音'
                : '通话中 (${roomName ?? '房间'})';
    final profileTag = _profileId == 'default' ? '' : ' [$_profileId]';
    try {
      await trayManager.setToolTip('托梦$profileTag - $statusSuffix');
      await trayManager.setContextMenu(
        Menu(
          items: <MenuItem>[
            MenuItem(
              key: 'show_window',
              label: '显示《托梦》主窗口',
            ),
            MenuItem.separator(),
            MenuItem.checkbox(
              key: 'toggle_mute',
              label: isMuted ? '取消静音' : '静音麦克风',
              checked: isMuted,
              disabled: !inRoom,
            ),
            MenuItem.checkbox(
              key: 'toggle_deafen',
              label: isDeafened ? '取消闭耳' : '闭耳（静音并屏蔽队友）',
              checked: isDeafened,
              disabled: !inRoom,
            ),
            MenuItem.separator(),
            MenuItem(
              key: 'quit_app',
              label: '退出托梦',
            ),
          ],
        ),
      );
    } catch (error) { Diagnostics.issue('window',error); }
  }

  @override
  void onWindowClose() {
    if (!_windowReady) {
      return;
    }
    if (_quitting) return;
    if (_trayReady && shell.closeToTray.value) {
      unawaited(windowManager.hide());
      unawaited(shell.firstTrayHint().catchError((Object _) {}));
    } else {
      if (!_trayController.isClosed) _trayController.add(TrayActionType.quitApp);
    }
  }

  @override
  void onTrayIconMouseDown() {
    if (_windowReady) {
      unawaited(windowManager.show());
      unawaited(windowManager.focus());
    }
    if (!_trayController.isClosed) {
      _trayController.add(TrayActionType.showWindow);
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show_window':
        if (_windowReady) {
          unawaited(windowManager.show());
          unawaited(windowManager.focus());
        }
        if (!_trayController.isClosed) {
          _trayController.add(TrayActionType.showWindow);
        }
      case 'toggle_mute':
        if (!_trayController.isClosed) {
          _trayController.add(TrayActionType.toggleMute);
        }
      case 'toggle_deafen':
        if (!_trayController.isClosed) {
          _trayController.add(TrayActionType.toggleDeafen);
        }
      case 'quit_app':
        if (!_trayController.isClosed) {
          _trayController.add(TrayActionType.quitApp);
        }
    }
  }

  @override
  Future<void> finishTrayQuit() async {
    if (_quitting) return;
    _quitting = true;
    try {
      await Diagnostics.instance?.flush().timeout(const Duration(milliseconds: 900));
    } catch (_) {
      // An unreachable monitor must not hold the installer open.
    }
    try {
      await trayManager.destroy().timeout(const Duration(milliseconds: 600));
      _trayReady = false;
    } catch (error) { Diagnostics.issue('tray',error); }
    if (_windowReady) {
      try {
        await windowManager.setPreventClose(false);
        await windowManager.destroy().timeout(const Duration(milliseconds: 900));
        return;
      } catch (error) { Diagnostics.issue('window',error); }
    }
    exit(0);
  }

  /// 开启或关闭后台全局 PTT 轮询（使用 `GetAsyncKeyState` 最高位 `0x8000` 只读判定，不注入、不吞键）。
  @override
  Future<void> configureGlobalPtt({
    required bool enabled,
    required PttKeyBinding binding,
  }) async {
    _pttEnabled = enabled;
    _pttBinding = binding;
    _pttPollTimer?.cancel();
    _pttPollTimer = null;

    if (!enabled) {
      if (_pttLastPressed) {
        _pttLastPressed = false;
        if (!_pttController.isClosed) {
          _pttController.add(
            PttKeyEvent(
              pressed: false,
              virtualKeyCode: binding.virtualKeyCode,
              timestamp: DateTime.now(),
            ),
          );
        }
      }
      return;
    }

    _pttLastPressed = false;
    _pttPollTimer = Timer.periodic(_pttPollInterval, (_) {
      pollPttKeyStateOnce();
    });
  }

  /// 执行单次只读键位状态检查（暴露为公开方法以便单测直接验证键盘与鼠标侧键 `VK_XBUTTON1/2` 和异常安全静音）。
  void pollPttKeyStateOnce() {
    if (!_pttEnabled || _pttController.isClosed) {
      return;
    }
    try {
      final isPressed = !WindowsGameTools.recordingKey &&
          _pttBinding.matches((key)=>(_keyStateReader(key)&0x8000)!=0);
      if (isPressed != _pttLastPressed) {
        _pttLastPressed = isPressed;
        _pttController.add(
          PttKeyEvent(
            pressed: isPressed,
            virtualKeyCode: _pttBinding.virtualKeyCode,
            timestamp: DateTime.now(),
          ),
        );
      }
    } catch (e) {
      _pttEnabled = false;
      _pttLastPressed = false;
      _pttPollTimer?.cancel();
      _pttPollTimer = null;
      _pttController.add(
        PttKeyEvent(
          pressed: false,
          virtualKeyCode: _pttBinding.virtualKeyCode,
          timestamp: DateTime.now(),
          isErrorSafeMute: true,
          errorMessage: '全局按键说话读取失败（$e），已自动安全静音防误开麦',
        ),
      );
    }
  }

  @override
  Future<MicPermissionState> checkMicrophonePermission() async =>
      MicPermissionState.granted;

  @override
  Future<MicPermissionState> requestMicrophonePermission() async =>
      MicPermissionState.granted;

  @override
  Future<bool> openAppSettings() async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      await Process.start(
        'cmd',
        const <String>['/c', 'start', '', 'ms-settings:privacy-microphone'],
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Opens the Communications tab without changing a Windows setting.
  static Future<bool> openCommunicationsSettings() async {
    if (!Platform.isWindows) return false;
    final windows = Platform.environment['SystemRoot'];
    if (windows == null || windows.isEmpty) return false;
    final system = p.join(windows, 'System32');
    try {
      await Process.start(
        p.join(system, 'control.exe'),
        const ['mmsys.cpl,,3'],
        workingDirectory: system,
        mode: ProcessStartMode.detached,
      );
      return true;
    } on ProcessException {
      return false;
    }
  }

  @override
  Future<void> startCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {
    await syncTrayState(
      inRoom: true,
      isMuted: config.isMuted,
      isDeafened: config.isDeafened,
      roomName: config.roomName,
    );
  }

  @override
  Future<void> updateCallBackgroundSession(
    CallSessionNotificationConfig config,
  ) async {
    await syncTrayState(
      inRoom: true,
      isMuted: config.isMuted,
      isDeafened: config.isDeafened,
      roomName: config.roomName,
    );
  }

  @override
  Future<void> stopCallBackgroundSession() async {
    await syncTrayState(
      inRoom: false,
      isMuted: false,
      isDeafened: false,
    );
  }

  @override
  Future<List<PlatformAudioDevice>> listAudioDevices() async {
    if (!Platform.isWindows) {
      return const <PlatformAudioDevice>[];
    }
    try {
      _listenForAudioDeviceChanges();
      final devices = await lk.Hardware.instance.enumerateDevices();
      final defaults = await _monitor.refresh();
      final result = <PlatformAudioDevice>[];
      for (final d in devices) {
        if (d.kind != 'audioinput' && d.kind != 'audiooutput') {
          continue;
        }
        final isInput = d.kind == 'audioinput';
        final systemId = isInput ? defaults?.input : defaults?.output;
        final activeId =
            isInput ? _selectedInputDeviceId : _selectedOutputDeviceId;
        result.add(
          PlatformAudioDevice(
            id: d.deviceId,
            label: d.label.trim().isNotEmpty
                ? d.label.trim()
                : (isInput ? '默认麦克风' : '默认扬声器/耳机'),
            kind: isInput ? AudioDeviceKind.input : AudioDeviceKind.output,
            route: AudioOutputRoute.desktopDefault,
            isDefault: d.deviceId.isNotEmpty &&
                d.deviceId.toLowerCase() == systemId?.toLowerCase(),
            isActive: activeId != null && activeId == d.deviceId,
          ),
        );
      }
      return result;
    } catch (_) {
      return const <PlatformAudioDevice>[];
    }
  }

  @override
  Future<AudioOutputRoute> getCurrentAudioOutputRoute() async =>
      AudioOutputRoute.desktopDefault;

  @override
  Future<bool> setAudioOutputRoute(AudioOutputRoute route) async => false;

  @override
  Future<bool> selectAudioInputDevice(String deviceId) async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final inputs = await lk.Hardware.instance.audioInputs();
      final matched = inputs.where((d) => d.deviceId == deviceId).firstOrNull;
      if (matched == null) {
        return false;
      }
      await lk.Hardware.instance.selectAudioInput(matched);
      _selectedInputDeviceId = matched.deviceId;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> selectAudioOutputDevice(String deviceId) async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final outputs = await lk.Hardware.instance.audioOutputs();
      final matched = outputs.where((d) => d.deviceId == deviceId).firstOrNull;
      if (matched == null) {
        return false;
      }
      await lk.Hardware.instance.selectAudioOutput(matched);
      _selectedOutputDeviceId = matched.deviceId;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String> getProfileStorageDirectory() async {
    final base = await getApplicationSupportDirectory();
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
    final installerPath = request.verifiedInstallerPath?.trim();
    if (installerPath == null || installerPath.isEmpty) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '缺少已校验的 Windows 安装包路径',
      );
    }
    if (request.kind != PlatformUpdateKind.windowsInnoInstaller ||
        p.basename(installerPath) != 'TuoMeng-${request.version}-windows-x64-setup.exe') {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '安装程序必须为 .exe 文件',
      );
    }
    final file = File(installerPath);
    if (!file.existsSync()) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '找不到已下载的更新安装程序',
      );
    }
    if (!Platform.isWindows) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '当前非 Windows 运行环境，跳过拉起 Inno Setup 安装器',
      );
    }

    try {
      // 首装走向导。应用内更新仅由安装器的专用 [Run] 条目启动一次新版。
      final args = <String>[
        '/SILENT',
        '/NORESTART',
        '/NOCLOSEAPPLICATIONS',
        '/NORESTARTAPPLICATIONS',
        '/TUOMENGUPDATE=1',
        '/TUOMENGPID=$pid',
      ];
      await Process.start(
        installerPath,
        args,
        mode: ProcessStartMode.detached,
      );
      return const PlatformUpdateTriggerResult(
        launched: true,
        requiresAppExit: true,
        message: '已启动托梦安装程序，应用即将退出以完成覆盖升级',
      );
    } catch (_) {
      return const PlatformUpdateTriggerResult(
        launched: false,
        requiresAppExit: false,
        message: '无法启动安装程序，请稍后重试。',
      );
    }
  }

  @override
  Future<bool> openExternalUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    if (!Platform.isWindows) {
      return false;
    }
    try {
      if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_enableNativeDesktopChrome && Platform.isWindows) shell.dispose();
    watchDefaultDevices(false);
    _pttPollTimer?.cancel();
    _pttPollTimer = null;
    await _deviceChangeSub?.cancel();
    _deviceChangeSub = null;
    if (_windowReady) {
      windowManager.removeListener(this);
    }
    if (_trayReady) {
      trayManager.removeListener(this);
      try {
        await trayManager.destroy();
      } catch (error) { Diagnostics.issue('tray',error); }
    }
    await _lifecycleController.close();
    await _pttController.close();
    await _trayController.close();
  }
}
