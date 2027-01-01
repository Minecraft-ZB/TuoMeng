// ignore_for_file: experimental_member_use
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/android_call_audio.dart';
import 'package:tuomeng/platform/android_platform.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('L2-AND-04 speaker routing has just one native controller', () async {
    const app = MethodChannel(PlatformChannelNames.methods);
    const rtc = MethodChannel('FlutterWebRTC.Method');
    const livekit = MethodChannel('livekit_client');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final writes = <String>[];
    final unexpected = <String>[];
    final bridge = AndroidPlatformBridge(methodChannel: app);
    addTearDown(() async {
      await bridge.dispose();
      messenger.setMockMethodCallHandler(rtc, null);
      messenger.setMockMethodCallHandler(livekit, null);
      messenger.setMockMethodCallHandler(app, null);
    });
    messenger.setMockMethodCallHandler(app, (call) async {
      if (call.method != 'setAudioOutputRoute') unexpected.add(call.method);
      writes.add(call.arguments['route'] as String);
      return true;
    });
    for (final sdk in [rtc, livekit]) {
      messenger.setMockMethodCallHandler(sdk, (call) async {
        if (call.method != 'initialize') unexpected.add(call.method);
        expect(
          lk.AudioManager.instance.managementMode,
          lk.AudioSessionManagementMode.manual,
        );
        return null;
      });
    }
    await initializeAndroidAudioSession();
    expect(
      lk.AudioManager.instance.managementMode,
      lk.AudioSessionManagementMode.manual,
    );
    for (final route in [
      AudioOutputRoute.speaker,
      AudioOutputRoute.bluetooth,
      AudioOutputRoute.earpiece,
    ]) {
      expect(await bridge.setAudioOutputRoute(route), isTrue);
    }
    expect(writes, ['speaker', 'bluetooth', 'earpiece']);
    expect(unexpected, isEmpty);
    // Linux test hosts cannot execute an Android-only SDK branch. Also make
    // a second owner introduced behind Platform.isAndroid fail the test.
    for (final unit in [
      'core/android_call_audio',
      'core/livekit_adapter',
      'platform/android_platform',
    ]) {
      expect(
        File('lib/$unit.dart').readAsStringSync(),
        isNot(
          matches(
            RegExp(
              r'\.(setSpeakerOutputPreferred|setSpeakerphoneOn|setPreferSpeakerOutput)\(',
            ),
          ),
        ),
      );
    }
  });
}
