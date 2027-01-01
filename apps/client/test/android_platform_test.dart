import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/mic_policy.dart';
import 'package:tuomeng/platform/android_platform.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel(PlatformChannelNames.methods);
  const eventChannel = EventChannel(PlatformChannelNames.events);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> recordedCalls;
  late AndroidPlatformBridge bridge;
  MockStreamHandlerEventSink? activeEventSink;

  void installMockEventStream() {
    messenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (Object? arguments, MockStreamHandlerEventSink events) {
          activeEventSink = events;
        },
        onCancel: (Object? arguments) {
          activeEventSink = null;
        },
      ),
    );
  }

  setUp(() {
    recordedCalls = <MethodCall>[];
    activeEventSink = null;
    bridge = AndroidPlatformBridge(
      profileId: 'squad-alpha',
      methodChannel: methodChannel,
      eventChannel: eventChannel,
    );
  });

  tearDown(() async {
    await bridge.dispose();
    messenger.setMockMethodCallHandler(methodChannel, null);
    messenger.setMockStreamHandler(eventChannel, null);
  });

  test('update Wi-Fi policy asks the process route and defaults to false', () async {
    for (final answer in [true, false, null]) {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        expect(call.method, 'isUpdateOnWifi');
        return answer;
      });
      expect(await bridge.isUpdateOnWifi(), answer == true);
    }
  });

  group('AndroidPlatformBridge identity and storage', () {
    test('exposes frozen Android platform metadata and isolated profile dir',
        () async {
      final tempRoot =
          await Directory.systemTemp.createTemp('tuomeng_android_test_');
      addTearDown(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });

      final customBridge = AndroidPlatformBridge(
        profileId: '  team/01?  ',
        methodChannel: methodChannel,
        eventChannel: eventChannel,
        supportDirectoryProvider: () async => tempRoot,
      );
      addTearDown(customBridge.dispose);

      expect(customBridge.platformName, 'android');
      expect(customBridge.updatePlatformKey, 'android-universal');
      expect(customBridge.supportedUpdateKind, PlatformUpdateKind.androidApk);
      expect(customBridge.supportsAudioOutputRouteSwitch, isTrue);
      expect(customBridge.supportsGlobalPtt, isFalse);
      expect(customBridge.supportsTray, isFalse);
      expect(customBridge.profileId, 'team_01_');
      expect(customBridge.preferencesKeyPrefix, 'profile_team_01__');

      final profileDir = await customBridge.getProfileStorageDirectory();
      expect(await Directory(profileDir).exists(), isTrue);
      expect(profileDir.endsWith('team_01_'), isTrue);
    });
  });

  group('Microphone permission denial -> settings -> recovery flow', () {
    test('handles denied, permanentlyDenied, openAppSettings, and recovery',
        () async {
      var permissionState = 'denied';
      var requestAttempts = 0;
      var settingsOpened = false;

      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'checkMicrophonePermission':
            return permissionState;
          case 'requestMicrophonePermission':
            requestAttempts += 1;
            if (requestAttempts == 1) {
              permissionState = 'denied';
            } else {
              permissionState = 'permanentlyDenied';
            }
            return permissionState;
          case 'openAppSettings':
            settingsOpened = true;
            // 模拟用户在系统设置页手动开启麦克风后返回《托梦》。
            permissionState = 'granted';
            return true;
          default:
            return null;
        }
      });

      expect(
        await bridge.checkMicrophonePermission(),
        MicPermissionState.denied,
      );

      final firstAttempt = await bridge.requestMicrophonePermission();
      expect(firstAttempt, MicPermissionState.denied);
      expect(
        AndroidPlatformBridge.permissionGuidanceMessage(firstAttempt),
        contains('重新授权'),
      );

      final secondAttempt = await bridge.requestMicrophonePermission();
      expect(secondAttempt, MicPermissionState.permanentlyDenied);
      expect(
        AndroidPlatformBridge.permissionGuidanceMessage(secondAttempt),
        contains('系统应用设置页'),
      );

      final opened = await bridge.openAppSettings();
      expect(opened, isTrue);
      expect(settingsOpened, isTrue);

      final recovered = await bridge.checkMicrophonePermission();
      expect(recovered, MicPermissionState.granted);
      expect(
        recordedCalls.map((c) => c.method).toList(),
        <String>[
          'checkMicrophonePermission',
          'requestMicrophonePermission',
          'requestMicrophonePermission',
          'openAppSettings',
          'checkMicrophonePermission',
        ],
      );
    });

    test('degrades safely on PlatformException without throwing', () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        throw PlatformException(code: 'PERM_ERROR', message: 'denied');
      });

      expect(
        await bridge.checkMicrophonePermission(),
        MicPermissionState.denied,
      );
      expect(
        await bridge.requestMicrophonePermission(),
        MicPermissionState.denied,
      );
      expect(await bridge.openAppSettings(), isFalse);
    });
  });

  group('Foreground call background service lifecycle', () {
    test('starts, updates, queries active state, and stops cleanly', () async {
      var running = false;
      Map<Object?, Object?>? lastPayload;

      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'startCallBackgroundSession':
            running = true;
            lastPayload = call.arguments as Map<Object?, Object?>?;
            return true;
          case 'updateCallBackgroundSession':
            lastPayload = call.arguments as Map<Object?, Object?>?;
            return running;
          case 'isBackgroundCallActive':
            return running;
          case 'stopCallBackgroundSession':
            running = false;
            return true;
          default:
            return null;
        }
      });

      await bridge.startCallBackgroundSession(
        const CallSessionNotificationConfig(
          roomName: '周五开黑',
          statusText: '低延迟通话中',
          isMuted: false,
          isDeafened: false,
          memberCount: 4,
        ),
      );
      expect(await bridge.isBackgroundCallActive(), isTrue);
      expect(lastPayload?['roomName'], '周五开黑');
      expect(lastPayload?['isMuted'], isFalse);
      expect(lastPayload?['memberCount'], 4);

      await bridge.updateCallBackgroundSession(
        const CallSessionNotificationConfig(
          roomName: '周五开黑',
          statusText: '麦克风已静音',
          isMuted: true,
          isDeafened: false,
          memberCount: 5,
        ),
      );
      expect(lastPayload?['isMuted'], isTrue);
      expect(lastPayload?['memberCount'], 5);

      await bridge.stopCallBackgroundSession();
      expect(await bridge.isBackgroundCallActive(), isFalse);
    });

    test('does not throw when native channel is absent or returns error',
        () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        throw PlatformException(
          code: 'MIC_PERMISSION_REQUIRED',
          message: 'missing mic permission',
        );
      });

      await expectLater(
        bridge.startCallBackgroundSession(
          const CallSessionNotificationConfig(
            roomName: '测试房',
            statusText: '连接中',
            isMuted: true,
            isDeafened: false,
          ),
        ),
        completes,
      );
      await expectLater(bridge.stopCallBackgroundSession(), completes);
    });
  });

  group('Audio device listing and output route switching', () {
    test('lists devices and switches speaker, earpiece, wired, and bluetooth',
        () async {
      var activeRoute = 'earpiece';

      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'listAudioDevices':
            return <Map<String, Object?>>[
              <String, Object?>{
                'id': 'android_out_1',
                'label': '听筒',
                'kind': 'output',
                'route': 'earpiece',
                'isDefault': true,
                'isActive': activeRoute == 'earpiece',
              },
              <String, Object?>{
                'id': 'android_out_2',
                'label': '扬声器',
                'kind': 'output',
                'route': 'speaker',
                'isDefault': false,
                'isActive': activeRoute == 'speaker',
              },
              <String, Object?>{
                'id': 'android_out_3',
                'label': '蓝牙耳机 Pro',
                'kind': 'output',
                'route': 'bluetooth',
                'isDefault': false,
                'isActive': activeRoute == 'bluetooth',
              },
              <String, Object?>{
                'id': 'android_out_4',
                'label': '有线耳机',
                'kind': 'output',
                'route': 'wiredHeadset',
                'isDefault': false,
                'isActive': activeRoute == 'wiredHeadset',
              },
              <String, Object?>{
                'id': 'android_in_10',
                'label': '机身麦克风',
                'kind': 'input',
                'route': 'earpiece',
                'isDefault': true,
                'isActive': true,
              },
            ];
          case 'getCurrentAudioOutputRoute':
            return activeRoute;
          case 'setAudioOutputRoute':
            final args = call.arguments as Map<Object?, Object?>;
            activeRoute = args['route'] as String;
            return true;
          case 'selectAudioOutputDevice':
            final args = call.arguments as Map<Object?, Object?>;
            if (args['deviceId'] == 'android_out_3') {
              activeRoute = 'bluetooth';
              return true;
            }
            return false;
          default:
            return null;
        }
      });

      final devices = await bridge.listAudioDevices();
      expect(devices.length, 5);
      expect(
        devices.where((d) => d.kind == AudioDeviceKind.output).map((d) => d.route),
        containsAll(<AudioOutputRoute>[
          AudioOutputRoute.earpiece,
          AudioOutputRoute.speaker,
          AudioOutputRoute.bluetooth,
          AudioOutputRoute.wiredHeadset,
        ]),
      );

      expect(await bridge.setAudioOutputRoute(AudioOutputRoute.speaker), isTrue);
      expect(await bridge.getCurrentAudioOutputRoute(), AudioOutputRoute.speaker);

      expect(
        await bridge.setAudioOutputRoute(AudioOutputRoute.bluetooth),
        isTrue,
      );
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.bluetooth,
      );

      expect(
        await bridge.setAudioOutputRoute(AudioOutputRoute.earpiece),
        isTrue,
      );
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.earpiece,
      );

      expect(
        await bridge.setAudioOutputRoute(AudioOutputRoute.wiredHeadset),
        isTrue,
      );
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.wiredHeadset,
      );

      // 不合法或桌面专用路由在 Dart 层直接拦截，不发往原生通道。
      final countBeforeInvalid = recordedCalls.length;
      expect(
        await bridge.setAudioOutputRoute(AudioOutputRoute.desktopDefault),
        isFalse,
      );
      expect(await bridge.setAudioOutputRoute(AudioOutputRoute.unknown), isFalse);
      expect(recordedCalls.length, countBeforeInvalid);

      expect(await bridge.selectAudioOutputDevice('android_out_3'), isTrue);
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.bluetooth,
      );
      expect(await bridge.selectAudioOutputDevice('  '), isFalse);
    });
  });

  group('EventChannel phone call interruption and route change passthrough',
      () {
    test('forwards phone call, audio focus, device hotplug, and notification events',
        () async {
      installMockEventStream();
      await bridge.initialize();

      final received = <CallLifecycleEvent>[];
      final sub = bridge.lifecycleEvents.listen(received.add);
      addTearDown(sub.cancel);

      // 模拟手动静音用户遇到来电打断 -> 挂断恢复 -> 蓝牙断开 -> 通知栏快捷操作。
      activeEventSink!.success(<String, Object?>{
        'type': 'phoneCallStarted',
        'timestampMs': 1735545601000,
        'reason': 'system_phone_call',
        'shouldResumeAudio': false,
      });
      activeEventSink!.success(<String, Object?>{
        'type': 'phoneCallEnded',
        'timestampMs': 1735545605000,
        'reason': 'audio_focus_regained',
        'shouldResumeAudio': true,
        'activeRoute': 'bluetooth',
      });
      activeEventSink!.success(<String, Object?>{
        'type': 'audioDeviceLost',
        'timestampMs': 1735545608000,
        'reason': '蓝牙耳机已断开，已自动安全静音',
        'shouldResumeAudio': true,
        'activeRoute': 'speaker',
      });
      activeEventSink!.success(<String, Object?>{
        'type': 'audioRouteChanged',
        'timestampMs': 1735545608100,
        'reason': 'audio_device_removed',
        'shouldResumeAudio': true,
        'activeRoute': 'speaker',
      });
      activeEventSink!.success(<String, Object?>{
        'type': 'notificationToggleMute',
        'timestampMs': 1735545610000,
        'reason': 'notification_action',
      });
      // 非法载荷应被安全忽略。
      activeEventSink!.success(<String, Object?>{'type': 'unknownEvent'});
      activeEventSink!.success('invalid_payload');

      await Future<void>.delayed(Duration.zero);

      expect(received.length, 5);
      expect(received[0].type, CallLifecycleEventType.phoneCallStarted);
      expect(received[0].shouldResumeAudio, isFalse);
      expect(received[0].reason, 'system_phone_call');

      expect(received[1].type, CallLifecycleEventType.phoneCallEnded);
      expect(received[1].shouldResumeAudio, isTrue);
      expect(received[1].activeRoute, AudioOutputRoute.bluetooth);

      expect(received[2].type, CallLifecycleEventType.audioDeviceLost);
      expect(received[2].activeRoute, AudioOutputRoute.speaker);

      expect(received[3].type, CallLifecycleEventType.audioRouteChanged);
      expect(received[3].activeRoute, AudioOutputRoute.speaker);

      expect(received[4].type, CallLifecycleEventType.notificationToggleMute);

      // 确认事件透传期间不会私自通过 MethodChannel 解除手动静音。
      expect(recordedCalls, isEmpty);
    });

    test(
        'preserves manual mute lock across phone call recovery and headset switches',
        () async {
      installMockEventStream();
      await bridge.initialize();

      final mutedPolicy = VoiceAudioPolicy(manualMuted: true);
      final livePolicy = VoiceAudioPolicy(manualMuted: false);

      final sub = bridge.lifecycleEvents.listen((event) {
        switch (event.type) {
          case CallLifecycleEventType.phoneCallStarted:
          case CallLifecycleEventType.audioInterruptionBegan:
            mutedPolicy.onSystemInterruptionBegan();
            livePolicy.onSystemInterruptionBegan();
          case CallLifecycleEventType.phoneCallEnded:
          case CallLifecycleEventType.audioInterruptionEnded:
            mutedPolicy.onSystemInterruptionEnded();
            livePolicy.onSystemInterruptionEnded();
          case CallLifecycleEventType.audioRouteChanged:
            mutedPolicy.onAudioRouteChanged();
            livePolicy.onAudioRouteChanged();
          case CallLifecycleEventType.audioDeviceLost:
            mutedPolicy.triggerSafeMute();
            livePolicy.triggerSafeMute();
          default:
            break;
        }
      });
      addTearDown(sub.cancel);

      activeEventSink!.success(<String, Object?>{
        'type': 'phoneCallStarted',
        'reason': 'system_phone_call',
        'shouldResumeAudio': false,
      });
      await Future<void>.delayed(Duration.zero);
      expect(mutedPolicy.shouldPublishMicrophone, isFalse);
      expect(livePolicy.shouldPublishMicrophone, isFalse);

      activeEventSink!.success(<String, Object?>{
        'type': 'phoneCallEnded',
        'reason': 'audio_focus_regained',
        'shouldResumeAudio': true,
        'activeRoute': 'bluetooth',
      });
      activeEventSink!.success(<String, Object?>{
        'type': 'audioRouteChanged',
        'reason': 'user_selected_speaker',
        'shouldResumeAudio': true,
        'activeRoute': 'speaker',
      });
      await Future<void>.delayed(Duration.zero);

      // 手动静音者绝不因来电恢复或换耳机自动开麦；未静音者恢复上行。
      expect(mutedPolicy.manualMuted, isTrue);
      expect(mutedPolicy.shouldPublishMicrophone, isFalse);
      expect(livePolicy.shouldPublishMicrophone, isTrue);

      // 耳机意外断开时双方均进入安全静音，防止切到机身麦意外热麦。
      activeEventSink!.success(<String, Object?>{
        'type': 'audioDeviceLost',
        'reason': '蓝牙耳机已断开，已自动安全静音',
        'activeRoute': 'speaker',
      });
      await Future<void>.delayed(Duration.zero);
      expect(mutedPolicy.shouldPublishMicrophone, isFalse);
      expect(livePolicy.manualMuted, isTrue);
      expect(livePolicy.shouldPublishMicrophone, isFalse);
    });
  });

  group('Verified APK overlay update trigger boundaries', () {
    test('rejects invalid request kind, missing path, and non-apk suffix',
        () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        return <String, Object?>{'launched': true};
      });

      final wrongKind = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.windowsInnoInstaller,
          version: '0.1.1',
          buildNumber: 2,
          verifiedInstallerPath:
              '/data/user/0/io.github.minecraftzb.tuomeng/cache/updates/setup.exe',
        ),
      );
      expect(wrongKind.launched, isFalse);
      expect(wrongKind.message, contains('APK'));

      final missingPath = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.androidApk,
          version: '0.1.1',
          buildNumber: 2,
        ),
      );
      expect(missingPath.launched, isFalse);
      expect(missingPath.message, contains('缺少'));

      final nonApk = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.androidApk,
          version: '0.1.1',
          buildNumber: 2,
          verifiedInstallerPath:
              '/data/user/0/io.github.minecraftzb.tuomeng/cache/updates/payload.zip',
        ),
      );
      expect(nonApk.launched, isFalse);
      expect(nonApk.message, contains('.apk'));

      // 全部在 Dart 边界提前拦截，未调用原生安装器。
      expect(recordedCalls, isEmpty);
    });

    test('handles install permission prompt, successful launch, and errors',
        () async {
      const verifiedApkPath =
          '/data/user/0/io.github.minecraftzb.tuomeng/cache/updates/TuoMeng-0.1.1.apk';

      var allowInstallPermission = false;
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        if (call.method == 'installApk') {
          final args = call.arguments as Map<Object?, Object?>;
          expect(args['apkPath'], verifiedApkPath);
          if (!allowInstallPermission) {
            return <String, Object?>{
              'launched': false,
              'needsInstallPermission': true,
              'message': '请先在系统设置中允许《托梦》安装应用更新',
            };
          }
          return <String, Object?>{
            'launched': true,
            'needsInstallPermission': false,
            'message': '已唤起系统安装器，请在系统界面确认覆盖升级',
          };
        }
        return null;
      });

      final needsPermResult = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.androidApk,
          version: '0.1.1',
          buildNumber: 2,
          verifiedInstallerPath: verifiedApkPath,
        ),
      );
      expect(needsPermResult.launched, isFalse);
      expect(needsPermResult.needsInstallPermission, isTrue);
      expect(needsPermResult.requiresAppExit, isFalse);

      allowInstallPermission = true;
      final okResult = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.androidApk,
          version: '0.1.1',
          buildNumber: 2,
          verifiedInstallerPath: verifiedApkPath,
        ),
      );
      expect(okResult.launched, isTrue);
      expect(okResult.needsInstallPermission, isFalse);
      expect(okResult.requiresAppExit, isFalse);
      expect(okResult.message, contains('系统安装器'));

      // 原生抛出异常时安全返回错误，不崩溃。
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        throw PlatformException(
          code: 'INSTALL_ERROR',
          message: '安装包签名校验未通过',
        );
      });
      final errorResult = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.androidApk,
          version: '0.1.1',
          buildNumber: 2,
          verifiedInstallerPath: verifiedApkPath,
        ),
      );
      expect(errorResult.launched, isFalse);
      expect(errorResult.message, '安装包签名校验未通过');
    });
  });

  group('Deep link and external URL safety', () {
    test('reads pending invite deep link and restricts external URL schemes',
        () async {
      String? pending =
          'tuomeng://join?server=https%3A%2F%2Fvoice.example.com&code=TM-ABCD-2345';

      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'getInitialDeepLink':
            return pending;
          case 'consumePendingDeepLink':
            final value = pending;
            pending = null;
            return value;
          case 'openExternalUrl':
            return true;
          default:
            return null;
        }
      });

      expect(await bridge.getInitialDeepLink(), contains('TM-ABCD-2345'));
      expect(await bridge.consumePendingDeepLink(), contains('TM-ABCD-2345'));
      expect(await bridge.getInitialDeepLink(), isNull);

      expect(await bridge.openExternalUrl('https://example.com/release'), isTrue);
      expect(await bridge.openExternalUrl('file:///data/local/tmp/a.apk'), isFalse);
      expect(await bridge.openExternalUrl('javascript:alert(1)'), isFalse);
    });
  });
}
