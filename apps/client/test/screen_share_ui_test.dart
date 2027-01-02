import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/api_client.dart';
import 'package:tuomeng/core/livekit_adapter.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/core/screen_share.dart';
import 'package:tuomeng/core/space_client.dart';
import 'package:tuomeng/features/room/space_voice.dart';
import 'package:tuomeng/features/dream_theme.dart';
import 'package:tuomeng/features/room/share_controls.dart';
import 'package:tuomeng/features/room/share_setup.dart';
import 'package:tuomeng/features/room/voice_dock.dart';
import 'package:tuomeng/platform/platform_bridge.dart';

class _Share extends ScreenShareController {
  @override
  bool get connected => true;
  @override
  bool get canShare => true;
  @override
  bool hasAudioSupport = true;
  @override
  bool hasWatchLayers = true;
  @override
  int viewers = 0;
  @override
  int activeLayers = 0;
  @override
  int? videoSendKbps, videoSendWidth, videoSendHeight, videoSendFps;
  @override
  int? videoRecvKbps, videoRecvWidth, videoRecvHeight, videoRecvFps;
  @override
  bool get hasRemoteAudio => true;
  @override
  bool get sendingShareAudio => starts.isNotEmpty && starts.last.quality.audio;
  @override
  bool sharing = false;
  @override
  String? watchingId;
  @override
  bool get watching => watchingId != null;
  @override
  List<SharedDesktop> streams = const [];
  @override
  String? error;
  @override
  String? status;
  @override
  String? watchStatus;
  @override
  double shareVolume = 1;
  final starts = <ShareChoice>[];
  @override
  Future<void> start(ShareSettings settings, {String? sourceId, bool window = false}) async {
    starts.add((sourceId: sourceId, window: window, quality: settings));
    sharing = true;
    notifyListeners();
  }

  @override
  Future<void> stop() async {
    sharing = false;
    notifyListeners();
  }

  @override
  Future<void> watch(String id) async {
    watchingId = id;
    notifyListeners();
  }

  @override
  Future<void> stopWatching() async {
    watchingId = null;
    notifyListeners();
  }

  @override
  Future<void> setShareVolume(double volume) async {
    shareVolume = volume;
    notifyListeners();
  }

  @override
  void clearError() {
    error = null;
    notifyListeners();
  }

  void refresh() => notifyListeners();
}

class _Bridge extends FallbackPlatformBridge {
  _Bridge(this.platformName);
  @override
  final String platformName;
  @override
  bool get supportsAudioOutputRouteSwitch => platformName == 'android';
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
  final _Share screenShare = _Share();
  @override
  int callGeneration = 1;
  @override
  NetworkMetricsSnapshot networkMetrics = const NetworkMetricsSnapshot();
  @override
  List<RoomMemberView> get members => [
    for (final (i, name) in ['小梦', '阿星', '酥酥'].indexed)
      RoomMemberView(
        participantId: 'member-$i',
        nickname: name,
        role: 'member',
        isLocal: i == 0,
        isSpeaking: i == 1,
        isMuted: i == 0,
        isHostMuted: false,
        isDeafened: false,
        inputMode: VoiceInputMode.vad,
        volume: 1,
        deviceKind: i == 1 ? 'mobile' : 'desktop',
        rttMs: 12.0 + i * 13,
      ),
  ];
  @override
  bool get isInRoom => true;
  @override
  bool isManualMuted = true;
  final micChanges = <bool>[];
  @override
  Future<void> setManualMuted(bool muted) async {
    micChanges.add(muted);
    isManualMuted = muted;
    notifyListeners();
  }

  @override
  RoomConnectionPhase get connectionPhase => RoomConnectionPhase.connected;
  ShareSettings? saved;
  @override
  Future<void> setShareQuality(ShareSettings settings) async {
    saved = settings;
  }

  @override
  void dispose() {
    screenShare.dispose();
    super.dispose();
  }
}

const sources = [
  SharedDesktop(id: 'video-a', identity: 'member-2', name: '正在玩游戏的第一位成员'),
  SharedDesktop(id: 'video-b', identity: 'member-1', name: '阿星'),
];

Finder _key(String value) => find.byKey(Key(value));

Future<_Call> _render(
  WidgetTester t, {
  bool phone = true,
  double width = 380,
  double height = 760,
  double scale = 1,
}) async {
  t.view.physicalSize = Size(width, height);
  t.view.devicePixelRatio = 1;
  final call = _Call(phone ? 'android' : 'windows');
  final space = SpaceDetail({
    'channels': [
      <String, dynamic>{'id': 'main', 'name': '大厅'},
    ],
    'members': [],
    'selfId': 'member-0',
    'role': 'member',
  });
  addTearDown(() async {
    t.view.resetPhysicalSize();
    t.view.resetDevicePixelRatio();
    call.dispose();
    await call.bridge.dispose();
  });
  await t.pumpWidget(
    MaterialApp(
      theme: dreamTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            Column(
              children: [
                ShareBroadcastBar(call),
                Expanded(
                  child: VoiceStage(
                    client: SpaceClient(call.api, '', '', 'space', '小队'),
                    data: space,
                    channel: space.channels.first,
                    room: call,
                    current: true,
                    switching: false,
                    join: null,
                  ),
                ),
                WorkspaceVoiceDock(
                  room: call,
                  serverName: '小队',
                  channelName: '大厅',
                  compact: phone || width < 620,
                  openSettings: () {},
                  openNetwork: () {},
                  openVoice: () {},
                ),
              ],
            ),
            ShareLayer(call),
          ],
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return call;
}

Future<void> tap(WidgetTester t, String key) async {
  await t.tap(_key(key));
  await t.pumpAndSettle();
}

// A publication with no decoded frame keeps the loading spinner active.
Future<void> _animateViewer(WidgetTester t) async {
  for (int i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 70));
  }
}

void mockDesktop(WidgetTester t) {
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    const MethodChannel('FlutterWebRTC.Event'),
    (call) async => null,
  );
  messenger.setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Method'), (call) async {
    if (call.method == 'getDesktopSources') {
      return {
        'sources': [
          for (final (index, name) in [
            '银河战场',
            '托梦',
            '主显示器',
            '副显示器',
            for (int i = 0; i < 40; i++) '工具 $i',
          ].indexed)
            {
              'name': name,
              'id': '$index',
              'type': index == 2 || index == 3 ? 'screen' : 'window',
              'thumbnailSize': {'width': 0, 'height': 0},
            },
        ],
      };
    }
    return null;
  });
}

void main() {
  test('settings migrate and retain only screen quality', () {
    const old = UserProfileSettings(clientId: 'test', manualMuted: true);
    final json = old.toJson()..removeWhere((key, _) => key.startsWith('share'));
    final profile = UserProfileSettings.fromJson(json, fallbackClientId: 'test');
    expect(
      (profile.shareWidth, profile.shareHeight, profile.shareFps, profile.shareKbps),
      (1280, 720, 30, 2500),
    );
    final saved = profile
        .copyWith(shareWidth: 1600, shareHeight: 900, shareFps: 48, shareKbps: 5984)
        .copyWith(nickname: 'name');
    final map = saved.toJson();
    expect(
      map.keys.where((k) => k.startsWith('share')),
      unorderedEquals(['shareWidth', 'shareHeight', 'shareFps', 'shareKbps']),
    );
    final parsed = UserProfileSettings.fromJson(map, fallbackClientId: 'test');
    expect(
      (parsed.shareWidth, parsed.shareHeight, parsed.shareFps, parsed.shareKbps),
      (1600, 900, 48, 5984),
    );
    expect(parsed.manualMuted, true);
  });

  testWidgets('Android with no media capture support cannot share sound', (t) async {
    final call = await _render(t, width: 360, height: 720);
    call.screenShare.hasAudioSupport = false;
    await tap(t, 'share_stage');
    expect(find.textContaining('2500 kbps'), findsOneWidget);
    expect(_key('share_sound'), findsNothing);
    expect(call.screenShare.starts, isEmpty);
    await tap(t, 'share_preset_自定义');
    await t.enterText(_key('share_setting_0'), '1281');
    await t.pump();
    expect(t.widget<FilledButton>(_key('share_start')).onPressed, isNull);
    for (final (i, value) in ['1600', '900', '48', '4700'].indexed) {
      await t.enterText(_key('share_setting_$i'), value);
      await t.pump();
    }
    await tap(t, 'share_start');
    final q = call.screenShare.starts.single;
    expect(
      (q.quality.width, q.quality.height, q.quality.fps, q.quality.bitrateKbps),
      (1600, 900, 48, 4700),
    );
    expect(q.quality.audio, false);
    expect(q.sourceId, isNull);
    expect(call.saved, q.quality);
    expect(call.isManualMuted, true);
    await tap(t, 'share_dock');
    expect(call.screenShare.sharing, false);
  });

  testWidgets('Android device audio is opt-in on each share, independent of the microphone', (
    t,
  ) async {
    final call = await _render(t, width: 320, height: 568);
    await tap(t, 'share_stage');
    final sound = _key('share_sound');
    await t.ensureVisible(sound);
    await t.pumpAndSettle();
    expect(find.text('共享设备声音'), findsOneWidget);
    expect(find.textContaining('即使只选一个应用'), findsOneWidget);
    expect(t.widget<SwitchListTile>(sound).value, false);
    await tap(t, 'share_sound');
    await tap(t, 'share_start');
    final first = call.screenShare.starts.single;
    expect((first.window, first.sourceId, first.quality.audio), (false, null, true));
    expect(find.text('正在共享画面和声音'), findsOneWidget);
    expect(call.isManualMuted, true);
    await tap(t, 'stop_broadcast');
    await tap(t, 'share_stage');
    expect(t.widget<SwitchListTile>(sound).value, false);
    await tap(t, 'share_start');
    expect(call.screenShare.starts.last.quality.audio, false);
    expect(call.micChanges, isEmpty);
    expect(call.isManualMuted, true);
    await tap(t, 'stop_broadcast');
  });

  testWidgets('Windows selects one of many windows, switches sources and resets sound', (t) async {
    mockDesktop(t);
    final call = await _render(t, phone: false, width: 1140, height: 760);
    await tap(t, 'share_dock');
    await t.enterText(_key('share_search'), '工具 39');
    await t.pumpAndSettle();
    await tap(t, 'share_source_43');
    await tap(t, 'share_sound');
    await tap(t, 'share_reselect');
    await tap(t, 'share_source_1');
    expect(_key('share_sound'), findsNothing);
    await tap(t, 'share_reselect');
    await tap(t, 'share_tab_true');
    await tap(t, 'share_source_3');
    expect(t.widget<SwitchListTile>(_key('share_sound')).value, false);
    await tap(t, 'share_preset_高帧');
    await tap(t, 'share_start');
    final screen = call.screenShare.starts.single;
    expect(
      (screen.window, screen.sourceId, screen.quality.fps, screen.quality.audio),
      (false, '3', 60, false),
    );
    await tap(t, 'stop_broadcast');
    await tap(t, 'share_stage');
    await tap(t, 'share_source_0');
    await tap(t, 'share_sound');
    await tap(t, 'share_start');
    final window = call.screenShare.starts.last;
    expect((window.window, window.sourceId, window.quality.audio), (true, '0', true));
    expect(find.text('正在共享画面和声音'), findsOneWidget);
    await tap(t, 'stop_broadcast');
    expect(call.screenShare.sharing, false);
  });

  testWidgets('stale dialog cannot publish into a different session', (t) async {
    final call = await _render(t);
    await tap(t, 'share_stage');
    call.callGeneration++;
    await tap(t, 'share_start');
    expect(call.screenShare.starts, isEmpty);
    expect(call.saved, isNull);
    expect(find.textContaining('通话状态已改变'), findsOneWidget);
  });

  testWidgets('view by choice, switch one stream, mute share, drag, expand and close', (t) async {
    final call = await _render(t, width: 360);
    final share = call.screenShare
      ..streams = sources
      ..refresh();
    await t.pumpAndSettle();
    expect(share.watching, false);
    await tap(t, 'share_watch');
    Future<void> settle() => _animateViewer(t);

    await t.tap(_key('watch_video-b'));
    await settle();
    expect(share.watchingId, 'video-b');
    expect(find.textContaining('正在加载'), findsOneWidget);
    await t.tap(find.byTooltip('切换共享画面'));
    await settle();
    await t.tap(_key('watch_video-a'));
    await settle();
    expect(share.watchingId, 'video-a');
    await t.tap(find.byTooltip('共享声音'));
    await settle();
    await t.tap(find.byTooltip('静音').last);
    await t.pump();
    expect(share.shareVolume, 0);
    await t.binding.handlePopRoute();
    await settle();
    await t.tap(find.byTooltip('悬浮小窗'));
    await settle();
    final before = t.getTopLeft(find.byTooltip('展开观看'));
    await t.drag(find.byTooltip('展开观看'), const Offset(-60, 100));
    await settle();
    expect(t.getTopLeft(find.byTooltip('展开观看')).dy, greaterThan(before.dy));
    await t.tap(find.byTooltip('展开观看'));
    await settle();
    expect(find.byTooltip('悬浮小窗'), findsOneWidget);
    await t.tap(find.byTooltip('停止观看'));
    await settle();
    expect(share.watching, false);
    expect(call.isManualMuted, true);
    expect(t.takeException(), isNull);
  });

  testWidgets('back minimizes only the video and remote departure removes it', (t) async {
    final call = await _render(t, width: 375);
    final share = call.screenShare
      ..streams = [sources.first]
      ..refresh();
    await t.pumpAndSettle();
    await t.tap(_key('share_watch'));
    await t.pump();
    await t.pump();
    expect(share.watchingId, 'video-a');
    await t.tap(find.byTooltip('全屏观看'));
    await t.pump();
    expect(find.byTooltip('退出全屏'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.byTooltip('展开观看'), findsOneWidget);
    expect(share.watching, true);
    share
      ..streams = []
      ..watchingId = null
      ..refresh();
    await t.pumpAndSettle();
    expect(_key('share_viewer'), findsNothing);
    expect(_key('share_watch'), findsNothing);
    expect(call.isManualMuted, true);
  });

  testWidgets('watch quality only changes this receiver, old single streams cannot switch', (
    t,
  ) async {
    final call = await _render(t, width: 320, height: 568, scale: 1.3);
    final share = call.screenShare
      ..streams = sources
      ..watchingId = sources.first.id
      ..refresh();
    await _animateViewer(t);
    await t.tap(_key('watch_stats'));
    await _animateViewer(t);
    expect(share.watchQuality, ShareWatchQuality.auto);
    expect(find.text('视频上行'), findsNothing);
    for (final option in [
      ShareWatchQuality.low,
      ShareWatchQuality.high,
      ShareWatchQuality.medium,
    ]) {
      await t.tap(_key('watch_quality_${option.name}'));
      await _animateViewer(t);
      expect(share.watchQuality, option);
      expect(share.watchingId, sources.first.id);
    }
    expect(share.starts, isEmpty);
    expect(call.saved, isNull);
    expect(call.micChanges, isEmpty);
    expect(call.isManualMuted, true);
    await t.tap(find.byTooltip('关闭实时数据'));
    await _animateViewer(t);
    expect(find.text('画质 · 均衡'), findsOneWidget);
    share
      ..hasWatchLayers = false
      ..watchingId = sources.last.id
      ..refresh();
    await _animateViewer(t);
    await t.tap(_key('watch_stats'));
    await _animateViewer(t);
    expect(find.textContaining('只发送一种画质'), findsOneWidget);
    for (final option in ShareWatchQuality.values) {
      expect(t.widget<TextButton>(_key('watch_quality_${option.name}')).onPressed, isNull);
    }
    await share.stopWatching();
    await t.pumpAndSettle();
    expect(find.text('这路观看已结束'), findsOneWidget);
    expect(_key('watch_quality_high'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('broadcast stats use measured values, update in place and expire on rejoin', (
    t,
  ) async {
    final call = await _render(t, phone: false, width: 980, height: 660);
    final share = call.screenShare
      ..sharing = true
      ..viewers = 1
      ..routeLabel = '备用线路'
      ..refresh();
    await t.pumpAndSettle();
    await tap(t, 'share_stats');
    expect(find.text('视频下行'), findsNothing);
    expect(find.text('备用线路'), findsOneWidget);
    expect(find.text('1280 × 720'), findsNothing);
    expect(find.text('采样中'), findsWidgets);
    expect(_key('watch_quality_high'), findsNothing);
    call.networkMetrics = const NetworkMetricsSnapshot(rttMs: 48.3);
    share
      ..videoSendWidth = 1080
      ..videoSendHeight = 1920
      ..videoSendFps = 19
      ..videoSendKbps = 930
      ..routeLabel = '直连'
      ..refresh();
    await t.pumpAndSettle();
    for (final value in ['直连', '1080 × 1920', '19 帧/秒', '930 kbps', '49 ms']) {
      expect(find.text(value), findsOneWidget);
    }
    expect(find.text('备用线路'), findsNothing);
    call.callGeneration++;
    share.refresh();
    await t.pumpAndSettle();
    expect(find.text('这次共享已结束'), findsOneWidget);
    expect(find.text('930 kbps'), findsNothing);
  });

  testWidgets('watch and share stats are distinct, scrollable and updated in landscape', (t) async {
    final call = await _render(t, width: 684, height: 320, scale: 1.3);
    final share = call.screenShare
      ..sharing = true
      ..viewers = 3
      ..activeLayers = 2
      ..videoSendWidth = 1152
      ..videoSendHeight = 648
      ..videoSendFps = 28
      ..videoSendKbps = 1931
      ..watchingId = sources.last.id
      ..streams = sources
      ..videoRecvWidth = 640
      ..videoRecvHeight = 360
      ..videoRecvFps = 17
      ..videoRecvKbps = 582
      ..refresh();
    await _animateViewer(t);
    await t.tap(_key('watch_stats'));
    await _animateViewer(t);
    await t.tap(_key('watch_quality_low'));
    await _animateViewer(t);
    for (final value in ['1152 × 648', '640 × 360', '28 帧/秒', '17 帧/秒', '1931 kbps', '582 kbps']) {
      expect(find.text(value), findsOneWidget);
    }
    await t.ensureVisible(find.text('语音往返延迟'));
    await _animateViewer(t);
    expect(find.text('语音往返延迟').hitTestable(), findsOneWidget);
    expect(share.watchQuality, ShareWatchQuality.low);
    expect(share.sharing, true);
    expect(share.watchingId, sources.last.id);
    expect(call.isManualMuted, true);
    expect(t.takeException(), isNull);
  });

  testWidgets('local share notice cannot hide remote loading and connectivity messages', (t) async {
    final call = await _render(t, width: 360);
    final share = call.screenShare
      ..sharing = true
      ..status = '等待观看，暂不传输画面'
      ..watchingId = sources.last.id
      ..streams = sources
      ..refresh();
    await _animateViewer(t);
    final visible = _key('share_viewer');
    expect(find.descendant(of: visible, matching: find.textContaining('正在加载')), findsOneWidget);
    expect(find.descendant(of: visible, matching: find.textContaining('等待观看')), findsNothing);
    share
      ..watchStatus = '网络拥堵，已暂停观看'
      ..refresh();
    await _animateViewer(t);
    expect(find.descendant(of: visible, matching: find.text('网络拥堵，已暂停观看')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('congestion, no audience and errors do not block stop', (t) async {
    final call = await _render(t, width: 380);
    final share = call.screenShare
      ..sharing = true
      ..refresh();
    await t.pumpAndSettle();
    expect(find.text('等待观看'), findsOneWidget);
    share
      ..status = '网络拥堵，已暂停画面'
      ..error = '暂时没有共享声音'
      ..refresh();
    await t.pumpAndSettle();
    expect(find.text('网络拥堵，已暂停画面'), findsOneWidget);
    expect(find.text('暂时没有共享声音'), findsOneWidget);
    await t.tap(find.byTooltip('关闭共享提示'));
    await t.pumpAndSettle();
    expect(share.error, isNull);
    await tap(t, 'stop_broadcast');
    expect(share.sharing, false);
    expect(call.isManualMuted, true);
  });

  for (final (w, h) in [(320.0, 568.0), (690.0, 330.0), (388.0, 820.0)]) {
    testWidgets('mobile bounds $w x $h large text', (t) async {
      final call = await _render(t, width: w, height: h, scale: 1.3);
      call.screenShare
        ..streams = sources
        ..sharing = true
        ..refresh();
      await t.pumpAndSettle();
      await tap(t, 'stop_broadcast');
      await tap(t, 'share_stage');
      await t.ensureVisible(_key('share_preset_自定义'));
      await tap(t, 'share_preset_自定义');
      expect(t.takeException(), isNull);
    });
  }
}
