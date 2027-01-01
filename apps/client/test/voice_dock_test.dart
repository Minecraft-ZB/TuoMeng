import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/features/room/voice_dock.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Bridge extends FallbackPlatformBridge {
  _Bridge(this.platformName);
  @override
  final String platformName;
  @override
  bool get supportsAudioOutputRouteSwitch => platformName != 'windows';
}

class _Call extends VoiceRoomController {
  _Call(String platform)
    : super(
        platformBridge: _Bridge(platform),
        profileStore: InMemoryProfileStore(),
        apiClient: TuoMengApiClient(),
        liveKitAdapter: RealLiveKitAdapter(),
      );

  @override
  RoomSessionData get session => RoomSessionData(
    roomId: 'room',
    roomName: '房间',
    participantId: 'local',
    nickname: '这是一个很长很长的昵称',
    role: 'member',
    isLocked: false,
    isHostMuted: false,
    sessionToken: '',
    sessionExpiresAt: DateTime.utc(2050),
    livekitUrl: '',
    livekitToken: '',
  );
  @override
  UserProfileSettings settings = const UserProfileSettings(clientId: 'test');
  @override
  bool isInRoom = true;
  @override
  bool isBusy = false;
  @override
  RoomConnectionPhase connectionPhase = RoomConnectionPhase.connected;
  @override
  NetworkMetricsSnapshot networkMetrics = const NetworkMetricsSnapshot(
    rttMs: 23.6,
  );
  @override
  bool isManualMuted = false;
  @override
  bool isHostMuted = false;
  @override
  bool isDeafened = false;
  @override
  VoiceInputMode inputMode = VoiceInputMode.vad;
  @override
  bool isPttTransmitting = false;
  @override
  AudioOutputRoute currentOutputRoute = AudioOutputRoute.unknown;
  bool ignoreRequest = false;

  @override
  bool canResumeCallAudio = false;
  @override
  bool get isInterruptedBySystem => canResumeCallAudio;
  @override
  int callGeneration = 1;
  Completer<bool>? audioRequest;

  @override
  Future<bool> resumeCallAudio() async {
    actions.add('resume');
    return audioRequest == null ? true : audioRequest!.future;
  }

  final actions = <String>[];
  void refresh() => notifyListeners();

  @override
  Future<void> setMicrophoneGainPercent(int percent) async {
    settings = settings.copyWith(microphoneGainPercent: percent);
    refresh();
  }

  @override
  Future<void> toggleMute() async {
    isManualMuted = !isManualMuted;
    refresh();
  }

  @override
  Future<void> toggleDeafen() async {
    isDeafened = !isDeafened;
    refresh();
  }

  @override
  Future<void> leaveRoom({String? notice, bool keepForMove = false}) async {
    actions.add('leave');
  }

  @override
  Future<void> setManualPttHeld(bool pressed) async {
    isPttTransmitting = pressed;
    actions.add(pressed ? 'down' : 'up');
    refresh();
  }

  @override
  Future<void> setInputMode(VoiceInputMode mode) async {
    inputMode = mode;
    refresh();
  }

  @override
  Future<void> selectAudioOutputRoute(AudioOutputRoute route) async {
    if (ignoreRequest) return;
    currentOutputRoute = route;
    refresh();
  }
}

_Call _fixture(WidgetTester tester, [String platform = 'windows']) {
  final room = _Call(platform);
  addTearDown(() async {
    room.dispose();
    await room.bridge.dispose();
  });
  return room;
}

Future<void> _render(
  WidgetTester tester,
  _Call room,
  double width, {
  bool compact = false,
  bool short = false,
  bool keyboard = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: width,
            child: MediaQuery(
              data: MediaQueryData(
                size: Size(width, short ? 320 : 568),
                viewInsets: EdgeInsets.only(
                  bottom: keyboard
                      ? 360
                      : short
                      ? 180
                      : 0,
                ),
                textScaler: TextScaler.linear(width == 300 ? 1.5 : 1),
              ),
              child: WorkspaceVoiceDock(
                room: room,
                serverName: '很长的名字也不会挡住语音控制',
                channelName: '今晚一起开黑吧',
                openSettings: () => room.actions.add('settings'),
                openVoice: () => room.actions.add('channel'),
                openNetwork: () => room.actions.add('network'),
                compact: compact,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _key(String value) => find.byKey(Key(value));

void main() {
  testWidgets('mobile hangup requires confirmation, cancellation never opens the mic', (tester) async {
    final room = _fixture(tester,'android')..isDeafened=true;
    await _render(tester,room,360,compact:true);
    await tester.tap(_key('mute_toggle_button'));
    await tester.pumpAndSettle();
    expect(find.text('已闭耳，请先取消闭耳'),findsOneWidget);
    await tester.tap(_key('leave_room_button'));
    await tester.pumpAndSettle();
    expect(room.actions,isEmpty);
    await tester.tap(find.text('继续通话'));
    await tester.pumpAndSettle();
    expect(room.actions,isEmpty);
    await tester.tap(_key('leave_room_button'));
    await tester.pumpAndSettle();
    await tester.tap(_key('confirm_leave_room'));
    await tester.pumpAndSettle();
    expect(room.actions,['leave']);
    room..isBusy = true..connectionPhase=RoomConnectionPhase.connecting..refresh();
    await tester.pumpAndSettle();
    await tester.tap(_key('leave_room_button'));
    expect(room.actions,['leave','leave']);
  });
  testWidgets(
    'Android audio recovery keeps mute and hangup across phone layouts',
    (tester) async {
      final room = _fixture(tester, 'android')
        ..canResumeCallAudio = true
        ..isManualMuted = true;
      final restore = _key('resume_call_audio_button');
      final leave = _key('leave_room_button');
      for (final width in [214.0, 300.0, 320.0, 360.0, 390.0, 760.0]) {
        for (final layout in ['portrait', 'landscape', 'keyboard']) {
          await _render(
            tester,
            room,
            width,
            compact: true,
            short: layout == 'landscape',
            keyboard: layout == 'keyboard',
          );
          expect(find.text('声音被其他应用打断，仍在频道'), findsOneWidget);
          expect(find.text('恢复声音'), findsOneWidget);
          expect(restore.hitTestable(), findsOneWidget);
          expect(leave.hitTestable(), findsOneWidget);
          expect(tester.getSize(restore).height, greaterThanOrEqualTo(48));
          expect(tester.getSize(leave).width, greaterThanOrEqualTo(48));
          expect(
            tester.getSize(find.byType(WorkspaceVoiceDock)).height,
            lessThanOrEqualTo(layout == 'portrait' ? 116 : 52),
          );
          expect(tester.takeException(), isNull);
        }
      }
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(room.actions, ['resume']);
      // Only the native focus-gained event may restore the connected state.
      expect(restore, findsOneWidget);
      room
        ..canResumeCallAudio = false
        ..refresh();
      await tester.pumpAndSettle();
      expect(restore, findsNothing);
      expect(room.isManualMuted, isTrue);
      expect(leave.hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'retry is single-flight, scoped to the call and hidden on hangup',
    (tester) async {
      final room = _fixture(tester, 'android')
        ..canResumeCallAudio = true
        ..isManualMuted = true
        ..audioRequest = Completer<bool>();
      final restore = _key('resume_call_audio_button');
      final failure = find.text('请先暂停其他应用，再重试');
      await _render(tester, room, 320, compact: true);
      await tester.tap(restore);
      await tester.pump();
      expect(find.text('恢复中'), findsOneWidget);
      await _render(tester, room, 320, compact: true, keyboard: true);
      await tester.tap(restore);
      expect(room.actions, ['resume']);
      room.audioRequest!.complete(false);
      await tester.pumpAndSettle();
      expect(failure, findsOneWidget);
      room.audioRequest = Completer<bool>();
      await tester.tap(restore);
      await tester.pump();
      await tester.tap(_key('leave_room_button'));
      room
        ..isInRoom = false
        ..refresh();
      await tester.pump();
      room.audioRequest!.complete(false);
      await tester.pumpAndSettle();
      expect(failure, findsNothing);
      expect(restore, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(room.isManualMuted, isTrue);
      expect(room.actions, ['resume', 'resume', 'leave']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('delayed failure cannot cross a channel switch', (tester) async {
    final room = _fixture(tester, 'android')
      ..canResumeCallAudio = true
      ..audioRequest = Completer<bool>();
    await _render(tester, room, 360, compact: true);
    await tester.tap(_key('resume_call_audio_button'));
    await tester.pump();
    room
      ..callGeneration = 2
      ..refresh();
    await tester.pump();
    room.audioRequest!.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('请先暂停其他应用，再重试'), findsNothing);
    expect(find.text('恢复声音'), findsOneWidget);
    expect(room.actions, ['resume']);
  });

  testWidgets('mobile speaker toggles the real route and preserves mute', (
    tester,
  ) async {
    final room = _fixture(tester, 'android')
      ..isManualMuted = true
      ..currentOutputRoute = AudioOutputRoute.earpiece;
    await _render(tester, room, 320, compact: true);
    final speaker = _key('speaker_toggle_button');
    expect(find.text('免提关'), findsOneWidget);
    await tester.tap(speaker);
    await tester.pumpAndSettle();
    expect(room.currentOutputRoute, AudioOutputRoute.speaker);
    expect(find.text('免提开'), findsOneWidget);
    await tester.tap(speaker);
    await tester.pumpAndSettle();
    expect(room.currentOutputRoute, AudioOutputRoute.earpiece);
    room.ignoreRequest = true;
    await tester.tap(speaker);
    await tester.pumpAndSettle();
    expect(find.textContaining('手机没有切换'), findsOneWidget);
    expect(find.text('免提关'), findsOneWidget);
    expect(room.isManualMuted, isTrue);
  });

  testWidgets('mobile headphones require an explicit output selection', (
    tester,
  ) async {
    final room = _fixture(tester, 'android')
      ..currentOutputRoute = AudioOutputRoute.bluetooth;
    await _render(tester, room, 375, compact: true);
    await tester.tap(_key('speaker_toggle_button'));
    await tester.pumpAndSettle();
    expect(room.currentOutputRoute, AudioOutputRoute.bluetooth);
    await tester.tap(find.text('免提外放'));
    await tester.pumpAndSettle();
    expect(room.currentOutputRoute, AudioOutputRoute.speaker);
  });

  testWidgets('mobile reconnect always exposes exit and cannot open mic', (
    tester,
  ) async {
    final room = _fixture(tester, 'android')
      ..connectionPhase = RoomConnectionPhase.reconnecting
      ..isBusy = true
      ..isManualMuted = true;
    for (final short in [true, false]) {
      await _render(tester, room, 320, compact: true, short: short);
      expect(find.text('正在重连'), findsOneWidget);
      await tester.tap(_key('mute_toggle_button'));
      expect(room.isManualMuted, isTrue);
      await tester.tap(_key('leave_room_button'));
      expect(tester.takeException(), isNull);
    }
    expect(room.actions, ['leave', 'leave']);
  });

  testWidgets(
    'persistent dock keeps controls and gain accessible in a 210px rail',
    (tester) async {
      final room = _fixture(tester);
      await _render(tester, room, 210);
      expect(
        tester.getSize(find.byType(WorkspaceVoiceDock)).height,
        lessThanOrEqualTo(140),
      );
      expect(find.textContaining('24 ms'), findsOneWidget);
      room
        ..networkMetrics = const NetworkMetricsSnapshot(rttMs: 0.2)
        ..refresh();
      await tester.pumpAndSettle();
      expect(find.textContaining('1 ms'), findsOneWidget);
      expect(find.textContaining('0 ms'), findsNothing);
      for (final key in [
        'voice_network',
        'workspace_voice_channel',
        'workspace_voice_settings',
      ]) {
        await tester.tap(_key(key));
      }
      await tester.drag(_key('room_volume_local'), const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 200);
      await tester.tap(_key('volume_reset_local'));
      await tester.tap(_key('mute_toggle_button'));
      await tester.pumpAndSettle();
      expect(room.settings.microphoneGainPercent, 100);
      expect(find.text('已手动静音'), findsOneWidget);
      await tester.tap(_key('deafen_toggle_button'));
      await tester.pumpAndSettle();
      expect(room.isDeafened, isTrue);
      expect(room.isManualMuted, isTrue);
      await tester.tap(_key('leave_room_button'));
      expect(room.actions, ['network', 'channel', 'settings', 'leave']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'busy or muted calls cannot open the microphone, reconnect hides stale delay',
    (tester) async {
      final room = _fixture(tester)..isHostMuted = true;
      await _render(tester, room, 230);
      expect(find.text('房主禁麦中'), findsOneWidget);
      expect(
        tester.widget<IconButton>(_key('mute_toggle_button')).onPressed,
        isNull,
      );
      room
        ..isHostMuted = false
        ..isBusy = true
        ..connectionPhase = RoomConnectionPhase.reconnecting
        ..refresh();
      await tester.pumpAndSettle();
      expect(find.textContaining('24 ms'), findsNothing);
      expect(find.text('正在重连'), findsOneWidget);
      expect(tester.widget<IconButton>(_key('leave_room_button')).onPressed, isNotNull);
      for (final key in [
        'mute_toggle_button',
        'deafen_toggle_button',
      ]) {
        expect(tester.widget<IconButton>(_key(key)).onPressed, isNull);
      }
      expect(
        tester.widget<Slider>(_key('room_volume_local')).onChanged,
        isNull,
      );
      room
        ..isBusy = false
        ..connectionPhase = RoomConnectionPhase.connected
        ..networkMetrics = NetworkMetricsSnapshot(
          rttMs: 12,
          updatedAt: DateTime.now().subtract(const Duration(minutes: 1)),
        )
        ..refresh();
      await tester.pumpAndSettle();
      expect(find.textContaining('采样中'), findsOneWidget);
      expect(find.textContaining('12 ms'), findsNothing);
    },
  );

  testWidgets(
    'PTT releases only the matching pointer and survives compact resizing safely',
    (tester) async {
      final room = _fixture(tester)..inputMode = VoiceInputMode.ptt;
      await _render(tester, room, 224);
      final hold = _key('ptt_hold_button');
      final finger = await tester.startGesture(tester.getCenter(hold));
      await tester.pump();
      expect(room.isPttTransmitting, isTrue);
      await finger.cancel();
      await tester.pump();
      expect(room.isPttTransmitting, isFalse);
      final another = await tester.startGesture(tester.getCenter(hold));
      await tester.pump();
      await _render(tester, room, 300, compact: true, short: true);
      expect(room.isPttTransmitting, isFalse);
      await another.up();
      await tester.pumpAndSettle();
      expect(room.actions, ['down', 'up', 'down', 'up']);
      expect(tester.takeException(), isNull);
    },
  );

  for (final platform in ['android', 'ios', 'windows']) {
    testWidgets(
      '$platform controls fit a narrow phone, resized window and keyboard',
      (tester) async {
        final room = _fixture(tester, platform);
        for (final width in [300.0, 320.0, 375.0, 460.0, 568.0]) {
          for (final short in [false, true]) {
            await _render(tester, room, width, compact: true, short: short);
            expect(
              tester.getSize(find.byType(WorkspaceVoiceDock)).height,
              lessThanOrEqualTo(
                platform == 'windows' ? (short ? 44 : 84) : (short ? 52 : 116),
              ),
            );
            for (final key in [
              'mute_toggle_button',
              'deafen_toggle_button',
              'leave_room_button',
              'workspace_voice_settings',
              'workspace_voice_channel',
              'voice_network',
            ]) {
              expect(
                _key(key).hitTestable(),
                findsOneWidget,
                reason: '$key @ $width',
              );
            }
            if (platform != 'windows') {
              for (final key in [
                'mute_toggle_button',
                'deafen_toggle_button',
                'speaker_toggle_button',
                'leave_room_button',
              ]) {
                final size = tester.getSize(_key(key));
                expect(size.height, greaterThanOrEqualTo(48));
                if (!short || width >= 320) {
                  expect(size.width, greaterThanOrEqualTo(48));
                }
              }
              expect(find.byTooltip('切换音频输出路由'), findsOneWidget);
              expect(find.byTooltip('切换说话模式'), findsNothing);
              expect(find.byType(Slider), findsNothing);
            } else {
              expect(_key('room_volume_local').hitTestable(), findsOneWidget);
            }
            expect(tester.takeException(), isNull);
          }
        }
      },
    );
  }
}
