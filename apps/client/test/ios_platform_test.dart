import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuomeng/core/mic_policy.dart';
import 'package:tuomeng/platform/ios_platform.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel(PlatformChannelNames.methods);
  const eventChannel = EventChannel(PlatformChannelNames.events);

  late List<MethodCall> recordedCalls;
  late MockStreamHandlerEventSink? activeEventSink;
  late IosPlatformBridge bridge;

  setUp(() {
    recordedCalls = <MethodCall>[];
    activeEventSink = null;
    bridge = IosPlatformBridge(profileId: 'iphone-tester');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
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
  });

  tearDown(() async {
    await bridge.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(eventChannel, null);
  });

  void registerMethodMock(Future<Object?> Function(MethodCall call) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, (MethodCall call) async {
      recordedCalls.add(call);
      return handler(call);
    });
  }

  group('IosPlatformBridge 基本属性与 Profile 隔离', () {
    test('平台标识、更新契约与能力标志正确', () {
      expect(bridge.platformName, 'ios');
      expect(bridge.updatePlatformKey, 'ios');
      expect(bridge.supportedUpdateKind, PlatformUpdateKind.iosTestFlight);
      expect(bridge.supportsGlobalPtt, isFalse);
      expect(bridge.supportsTray, isFalse);
      expect(bridge.supportsAudioOutputRouteSwitch, isTrue);
      expect(bridge.supportsExplicitAudioDeviceSelection, isFalse);
      expect(bridge.profileId, 'iphone-tester');
      expect(bridge.preferencesKeyPrefix, 'profile_iphone-tester_');
    });

    test('支持按 profile 隔离本地数据目录', () async {
      final tempDir = await Directory.systemTemp.createTemp('tuomeng_ios_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final customBridge = IosPlatformBridge(
        profileId: 'player 1/../../bad',
        storageBaseDirectoryProvider: () async => tempDir.path,
      );
      addTearDown(customBridge.dispose);

      final profileDir = await customBridge.getProfileStorageDirectory();
      expect(Directory(profileDir).existsSync(), isTrue);
      expect(
        p.canonicalize(p.dirname(profileDir)),
        p.canonicalize(p.join(tempDir.path, 'profiles')),
      );
      expect(p.basename(profileDir), customBridge.profileId);
      expect(customBridge.profileId.contains('/'), isFalse);
      expect(customBridge.profileId.contains(r'\'), isFalse);
    });
  });

  group('麦克风权限与系统设置恢复流程', () {
    test('未授权 -> 请求被拒绝(permanentlyDenied) -> 引导打开系统设置 -> 返回已授权', () async {
      var permState = 'denied';
      var settingsOpened = false;

      registerMethodMock((call) async {
        switch (call.method) {
          case 'checkMicrophonePermission':
            return permState;
          case 'requestMicrophonePermission':
            permState = 'permanentlyDenied';
            return permState;
          case 'openAppSettings':
            settingsOpened = true;
            permState = 'granted';
            return true;
          default:
            return null;
        }
      });

      expect(
        await bridge.checkMicrophonePermission(),
        MicPermissionState.denied,
      );
      expect(
        await bridge.requestMicrophonePermission(),
        MicPermissionState.permanentlyDenied,
      );
      expect(await bridge.openAppSettings(), isTrue);
      expect(settingsOpened, isTrue);
      expect(
        await bridge.checkMicrophonePermission(),
        MicPermissionState.granted,
      );

      expect(
        recordedCalls.map((c) => c.method).toList(),
        <String>[
          'checkMicrophonePermission',
          'requestMicrophonePermission',
          'openAppSettings',
          'checkMicrophonePermission',
        ],
      );
    });

    test('原生通道抛出 PlatformException 时安全降级不崩溃', () async {
      registerMethodMock((call) async {
        throw PlatformException(code: 'ERR', message: 'simulated failure');
      });

      expect(
        await bridge.checkMicrophonePermission(),
        MicPermissionState.denied,
      );
      expect(await bridge.openAppSettings(), isFalse);
    });
  });

  group('后台 AVAudioSession 会话与音频路由切换', () {
    test('进房启停与更新后台会话正确透传配置参数', () async {
      registerMethodMock((call) async => null);

      const config = CallSessionNotificationConfig(
        roomName: '周五开黑',
        statusText: '语音通话中 · 4 人',
        isMuted: false,
        isDeafened: false,
        memberCount: 4,
      );

      await bridge.startCallBackgroundSession(config);
      expect(bridge.isCallSessionActive, isTrue);

      await bridge.updateCallBackgroundSession(
        const CallSessionNotificationConfig(
          roomName: '周五开黑',
          statusText: '已静音',
          isMuted: true,
          isDeafened: false,
          memberCount: 4,
        ),
      );

      await bridge.stopCallBackgroundSession();
      expect(bridge.isCallSessionActive, isFalse);

      expect(recordedCalls.length, 3);
      expect(recordedCalls[0].method, 'startCallBackgroundSession');
      expect(
        (recordedCalls[0].arguments as Map<Object?, Object?>)['roomName'],
        '周五开黑',
      );
      expect(recordedCalls[1].method, 'updateCallBackgroundSession');
      expect(
        (recordedCalls[1].arguments as Map<Object?, Object?>)['isMuted'],
        isTrue,
      );
      expect(recordedCalls[2].method, 'stopCallBackgroundSession');
    });

    test('枚举可用端口并在扬声器 / 听筒 / 蓝牙耳机间切换', () async {
      var activeRoute = 'earpiece';

      registerMethodMock((call) async {
        switch (call.method) {
          case 'listAudioDevices':
            return <Map<String, Object?>>[
              <String, Object?>{
                'id': 'bt_airpods_1',
                'label': 'AirPods Pro',
                'kind': 'output',
                'route': 'bluetooth',
                'isDefault': false,
                'isActive': activeRoute == 'bluetooth',
              },
              <String, Object?>{
                'id': 'ios_earpiece',
                'label': '听筒',
                'kind': 'output',
                'route': 'earpiece',
                'isDefault': true,
                'isActive': activeRoute == 'earpiece',
              },
              <String, Object?>{
                'id': 'ios_speaker',
                'label': '扬声器',
                'kind': 'output',
                'route': 'speaker',
                'isDefault': false,
                'isActive': activeRoute == 'speaker',
              },
            ];
          case 'getCurrentAudioOutputRoute':
            return activeRoute;
          case 'setAudioOutputRoute':
            final args = call.arguments as Map<Object?, Object?>;
            final next = args['route']?.toString();
            if (next == 'speaker' || next == 'earpiece' || next == 'bluetooth') {
              activeRoute = next!;
              return true;
            }
            return false;
          default:
            return null;
        }
      });

      final initialDevices = await bridge.listAudioDevices();
      expect(initialDevices.length, 3);
      expect(initialDevices[0].route, AudioOutputRoute.bluetooth);
      expect(initialDevices[0].label, 'AirPods Pro');
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.earpiece,
      );

      expect(await bridge.setAudioOutputRoute(AudioOutputRoute.speaker), isTrue);
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.speaker,
      );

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

      // 桌面端专用路由在 iOS 侧直接拦截，不穿透调用原生通道。
      final callsBeforeReject = recordedCalls.length;
      expect(
        await bridge.setAudioOutputRoute(AudioOutputRoute.desktopDefault),
        isFalse,
      );
      expect(recordedCalls.length, callsBeforeReject);
    });

    test('无原生插件宿主环境（MissingPluginException）时安全降级不崩溃', () async {
      // 未注册 methodChannel mock handler -> 触发 MissingPluginException
      await bridge.startCallBackgroundSession(
        const CallSessionNotificationConfig(
          roomName: '降级测试',
          statusText: '测试',
          isMuted: false,
          isDeafened: false,
        ),
      );
      await bridge.stopCallBackgroundSession();
      expect(await bridge.listAudioDevices(), isEmpty);
      expect(
        await bridge.getCurrentAudioOutputRoute(),
        AudioOutputRoute.unknown,
      );
      expect(await bridge.setAudioOutputRoute(AudioOutputRoute.speaker), isFalse);
      expect(await bridge.selectAudioInputDevice('mic-1'), isFalse);
      expect(await bridge.selectAudioOutputDevice('ios_speaker'), isFalse);
    });
  });

  group('系统来电中断恢复、蓝牙拔插与手动静音锁联动', () {
    test('来电打断 -> 结束恢复 -> 蓝牙断开事件实时透传，且严守手动静音最高优先级', () async {
      await bridge.initialize();
      expect(activeEventSink, isNotNull);

      final received = <CallLifecycleEvent>[];
      final sub = bridge.lifecycleEvents.listen(received.add);
      addTearDown(sub.cancel);

      // 模拟用户在来电前已开启手动静音。
      final policy = VoiceAudioPolicy(manualMuted: true);
      expect(policy.shouldPublishMicrophone, isFalse);

      // 1. 系统来电中断开始
      activeEventSink!.success(<String, Object?>{
        'type': 'audioInterruptionBegan',
        'timestampMs': 1735545600000,
        'reason': 'systemInterruption',
        'shouldResumeAudio': false,
        'activeRoute': 'bluetooth',
      });

      // 2. 来电结束，原生侧自动重新激活 AVAudioSession 并上报恢复事件
      activeEventSink!.success(<String, Object?>{
        'type': 'audioInterruptionEnded',
        'timestampMs': 1735545660000,
        'reason': 'interruptionEndedShouldResume',
        'shouldResumeAudio': true,
        'activeRoute': 'bluetooth',
      });

      // 3. 蓝牙耳机断开，自动切回听筒
      activeEventSink!.success(<String, Object?>{
        'type': 'audioRouteChanged',
        'timestampMs': 1735545670000,
        'reason': 'oldDeviceUnavailable',
        'shouldResumeAudio': true,
        'activeRoute': 'earpiece',
      });

      // 4. 忽略未知非法事件类型，不抛异常
      activeEventSink!.success(<String, Object?>{
        'type': 'unknownEventType',
        'timestampMs': 1735545680000,
      });

      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(received.length, 3);
      expect(received[0].type, CallLifecycleEventType.audioInterruptionBegan);
      expect(received[0].shouldResumeAudio, isFalse);
      expect(received[0].activeRoute, AudioOutputRoute.bluetooth);

      expect(received[1].type, CallLifecycleEventType.audioInterruptionEnded);
      expect(received[1].shouldResumeAudio, isTrue);
      expect(received[1].reason, 'interruptionEndedShouldResume');

      expect(received[2].type, CallLifecycleEventType.audioRouteChanged);
      expect(received[2].activeRoute, AudioOutputRoute.earpiece);
      expect(received[2].reason, 'oldDeviceUnavailable');

      // 驱动 VoiceAudioPolicy 验证：来电恢复 + 蓝牙断开绝不绕过手动静音锁！
      policy.onSystemInterruptionBegan();
      expect(policy.interruptedBySystem, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      policy.onSystemInterruptionEnded();
      expect(policy.interruptedBySystem, isFalse);
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);

      policy.onAudioRouteChanged();
      expect(policy.manualMuted, isTrue);
      expect(policy.shouldPublishMicrophone, isFalse);
    });
  });

  group('TestFlight 合规更新引导（严禁自下载替换二进制）', () {
    test('未配置 TestFlight 链接时返回清晰手动更新指引，不触发任何外部下载或安装调用', () async {
      registerMethodMock((call) async => true);

      final result = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.iosTestFlight,
          version: '0.1.1',
          buildNumber: 2,
          // 即使调用方误传本地路径，iOS 也绝不执行本地安装。
          verifiedInstallerPath: '/tmp/fake-update.ipa',
          testFlightUrl: '',
        ),
      );

      expect(result.launched, isFalse);
      expect(result.requiresAppExit, isFalse);
      expect(result.message, contains('TestFlight'));
      expect(result.message, contains('0.1.1'));
      expect(recordedCalls, isEmpty);
    });

    test('配置合法 https://testflight.apple.com 链接时通过原生通道打开 TestFlight', () async {
      String? openedUrl;
      registerMethodMock((call) async {
        if (call.method == 'openExternalUrl') {
          openedUrl =
              (call.arguments as Map<Object?, Object?>)['url']?.toString();
          return true;
        }
        return false;
      });

      final result = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.iosTestFlight,
          version: '0.1.1',
          buildNumber: 2,
          testFlightUrl: 'https://testflight.apple.com/join/AbCdEfGh',
        ),
      );

      expect(result.launched, isTrue);
      expect(result.requiresAppExit, isFalse);
      expect(openedUrl, 'https://testflight.apple.com/join/AbCdEfGh');
      expect(result.message, contains('已打开 TestFlight'));
    });

    test('支持 itms-beta:// 协议链接打开 TestFlight', () async {
      registerMethodMock((call) async => call.method == 'openExternalUrl');

      final result = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.iosTestFlight,
          version: '0.1.2',
          buildNumber: 3,
          testFlightUrl: 'itms-beta://testflight.apple.com/join/AbCdEfGh',
        ),
      );

      expect(result.launched, isTrue);
      expect(result.requiresAppExit, isFalse);
    });

    test('拦截非 TestFlight 域名或非法协议链接，防止误走第三方自下载安装', () async {
      registerMethodMock((call) async => true);

      final httpResult = await bridge.triggerPlatformUpdate(
        const PlatformUpdateRequest(
          kind: PlatformUpdateKind.iosTestFlight,
          version: '0.1.1',
          buildNumber: 2,
          testFlightUrl: 'https://example.com/TuoMeng.ipa',
        ),
      );
      expect(httpResult.launched, isFalse);
      expect(httpResult.message, contains('TestFlight'));
      expect(recordedCalls, isEmpty);

      final fileResult = await bridge.openExternalUrl('file:///etc/passwd');
      expect(fileResult, isFalse);
      expect(recordedCalls, isEmpty);
    });
  });
}
