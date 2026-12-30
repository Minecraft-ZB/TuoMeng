import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/update_service.dart';
import 'package:tuomeng/features/settings/settings_page.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Bridge extends FallbackPlatformBridge {
  _Bridge(this.platformName);

  @override
  final String platformName;

  @override
  bool get supportsExplicitAudioDeviceSelection => platformName == 'windows';
}

// Exercise the UI against controlled device changes. No platform devices are
// opened and the server and microphone are never contacted.
class _Room extends VoiceRoomController {
  _Room(PlatformBridge bridge)
    : super(
        platformBridge: bridge,
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(),
        liveKitAdapter: RealLiveKitAdapter(),
      );

  @override
  UserProfileSettings settings = const UserProfileSettings(clientId: 'test');
  @override
  String? microphoneGainError;
  @override
  String? audioDeviceWarning;
  @override
  List<PlatformAudioDevice> audioDevices = [];
  @override
  List<PlatformAudioDevice> get inputDevices =>
      audioDevices.where((d) => d.kind == AudioDeviceKind.input).toList();
  @override
  List<PlatformAudioDevice> get outputDevices =>
      audioDevices.where((d) => d.kind == AudioDeviceKind.output).toList();

  String? lastMic;
  String? lastOutput;
  @override
  Future<void> setMicrophoneGainPercent(int gain) async {
    settings = settings.copyWith(microphoneGainPercent: gain);
    notifyListeners();
  }

  @override
  Future<void> selectInputDevice(String id) async {
    lastMic = id;
    settings = settings.copyWith(
      selectedInputDeviceId: id,
      clearSelectedInputDevice: id.isEmpty,
    );
    notifyListeners();
  }

  @override
  Future<void> selectOutputDevice(String id) async {
    lastOutput = id;
    settings = settings.copyWith(
      selectedOutputDeviceId: id,
      clearSelectedOutputDevice: id.isEmpty,
    );
    notifyListeners();
  }

  void devices(List<PlatformAudioDevice> next) {
    audioDevices = next;
    notifyListeners();
  }
}

const _usb = PlatformAudioDevice(
  id: 'usb',
  label: '桌面麦克风',
  kind: AudioDeviceKind.input,
);
const _builtIn = PlatformAudioDevice(
  id: 'internal',
  label: '内置麦克风',
  kind: AudioDeviceKind.input,
  isDefault: true,
);
const _speaker = PlatformAudioDevice(
  id: 'bt',
  label: '蓝牙音箱',
  kind: AudioDeviceKind.output,
  isDefault: true,
);

Future<_Room> _open(WidgetTester tester, {String platform = 'windows'}) async {
  final bridge = _Bridge(platform);
  final room = _Room(bridge);
  final updates = TuoMengUpdateService(
    bridge: bridge,
    isInActiveCall: () => false,
  );
  addTearDown(() async {
    room.dispose();
    updates.dispose();
    await bridge.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      home: SettingsPage(controller: room, updateService: updates),
    ),
  );
  await tester.pumpAndSettle();
  return room;
}

void main() {
  testWidgets(
    'gain can reach 0 and 200 before loading devices and resets to 100',
    (tester) async {
      final room = await _open(tester);
      final slider = find.byKey(const Key('microphone_gain'));
      expect(tester.widget<Slider>(slider).value, 100);
      await tester.drag(slider, const Offset(800, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 200);
      expect(find.text('200%'), findsOneWidget);
      await tester.drag(slider, const Offset(-800, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 0);
      expect(find.textContaining('队友听不到'), findsOneWidget);
      room.microphoneGainError = '发送音量修改失败';
      await tester.tap(find.text('还原 100%'));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 100);
      expect(find.text('发送音量修改失败'), findsOneWidget);
      expect(room.audioDevices, isEmpty);
    },
  );

  testWidgets(
    'follow the actual default, pin each device, report loss and follow again',
    (tester) async {
      final room = await _open(tester);
      await tester.tap(find.text('设备'));
      await tester.pumpAndSettle();
      final mic = find.byKey(const Key('windows_input'));
      final out = find.byKey(const Key('windows_output'));
      String? selected(Finder field) =>
          tester.widget<DropdownButton<String>>(field).value;
      expect(selected(mic), '');
      expect(selected(out), '');
      room.devices([_usb, _builtIn, _speaker]);
      await tester.pumpAndSettle();
      expect(find.text('跟随系统 · 内置麦克风'), findsOneWidget);
      expect(find.text('跟随系统 · 蓝牙音箱'), findsOneWidget);
      Future<void> choose(Finder field, String label) async {
        await tester.tap(field);
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      await choose(mic, '桌面麦克风');
      await choose(out, '蓝牙音箱');
      expect(selected(mic), 'usb');
      expect(selected(out), 'bt');
      room.audioDeviceWarning = '设备切换未完成';
      room.devices([_builtIn]);
      await tester.pumpAndSettle();
      expect(selected(mic), 'usb');
      expect(selected(out), 'bt');
      expect(find.textContaining('已离线'), findsNWidgets(2));
      expect(find.text('设备切换未完成'), findsOneWidget);
      await choose(mic, '跟随系统 · 内置麦克风');
      await choose(out, '跟随系统');
      expect(room.lastMic, '');
      expect(room.lastOutput, '');
      room.devices([_usb.copyWith(isDefault: true), _speaker]);
      await tester.pumpAndSettle();
      expect(find.text('跟随系统 · 桌面麦克风'), findsOneWidget);
      expect(selected(mic), '');
      expect(selected(out), '');
    },
  );

  testWidgets('legacy aliases and duplicate devices yield one stable choice', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final room = await _open(tester);
    room.settings = room.settings.copyWith(
      selectedInputDeviceId: 'default',
      selectedOutputDeviceId: '',
    );
    room.devices([
      _builtIn.copyWith(id: 'default'),
      _usb,
      _usb,
      _speaker.copyWith(label: '蓝牙音箱（带有很长的描述和设备型号的音频设备）'),
    ]);
    await tester.tap(find.text('设备'));
    await tester.pumpAndSettle();
    final mic = tester.widget<DropdownButton<String>>(
      find.byKey(const Key('windows_input')),
    );
    expect(mic.value, '');
    expect(mic.items!.map((item) => item.value), ['', 'usb']);
    expect(find.text('跟随系统 · 内置麦克风'), findsOneWidget);
    expect(find.textContaining('跟随系统 · 蓝牙音箱'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile keeps its native audio settings', (tester) async {
    await _open(tester, platform: 'android');
    expect(find.byKey(const Key('microphone_gain')), findsNothing);
    await tester.tap(find.text('设备'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('windows_input')), findsNothing);
    expect(find.byKey(const Key('windows_output')), findsNothing);
  });
}
