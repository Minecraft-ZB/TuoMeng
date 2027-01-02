import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/rtc_network_metrics.dart';
import 'package:tuomeng/core/screen_share.dart';
import 'package:tuomeng/core/screen_share_meter.dart';
import 'package:tuomeng/core/screen_share_policy.dart';

void main() {
  test('Share defaults are one VP8 layer below the priority of speech', () {
    const s = ShareSettings();
    expect(
      (s.width, s.height, s.fps, s.bitrateKbps, s.audio),
      (1280, 720, 30, 2500, false),
    );
    final options = s.publish;
    expect(options.simulcast, isFalse);
    expect(options.backupVideoCodec.enabled, isFalse);
    expect(options.videoCodec, 'vp8');
    expect(options.screenShareEncoding!.maxBitrate, 2500000);
    expect(options.screenShareEncoding!.maxFramerate, 30);
    expect(options.screenShareEncoding!.bitratePriority, lk.Priority.veryLow);
    expect(s.capture('screen-A').deviceId, 'screen-A');
    expect(s.capture('screen-A').captureScreenAudio, isFalse);
  });

  test('Voice relay leaves headroom and never raises a lower custom limit', () {
    final b = VoiceFirstBudget();
    const high = ShareSettings(fps: 60, bitrateKbps: 16000);
    expect(b.plan(high, null, 1).bitrate, 16000000);
    b.viaStream = true;
    final stream = b.plan(high, null, 1);
    expect((stream.bitrate, stream.fps), (460000, 15));
    const low = ShareSettings(fps: 10, bitrateKbps: 300);
    final capped = b.plan(low, null, 1);
    expect((capped.bitrate, capped.fps), (300000, 10));
    b.state = VideoBudget.reduced;
    expect(b.plan(high, null, 1).bitrate, 153000);
    expect(b.plan(high, null, 0).active, isFalse);
    b.state = VideoBudget.paused;
    expect(b.plan(high, null, 1).active, isFalse);
  });

  test('A constrained listener protects voice until departure or expiry', () {
    const q = ShareSettings(width: 1920, height: 1080, fps: 60, audio: true);
    final peers = ViewerLeases();
    final budget = VoiceFirstBudget(viewers: peers);
    peers.mark('a', 0, watching: true);
    expect(budget.limits(q), same(q));
    peers.mark('a', 5, watching: true, viaStream: true);
    final limited = budget.limits(q);
    expect((limited.width, limited.height, limited.fps), (854, 480, 15));
    expect(budget.rate(q), 380);
    expect(budget.plan(q, (1920, 1080), 1).scale, 2.25);
    peers.mark('b', 10, watching: true);
    expect(budget.streamLimited, isTrue);
    peers.prune(13005, ['a', 'b']);
    expect(budget.limits(q), same(q));
    peers.mark('b', 13010, watching: true, viaStream: true);
    peers.mark('b', 13011, watching: false);
    expect(budget.streamLimited, isFalse);
  });

  test('Clamp persisted settings, preserve aspect ratio, never upscale', () {
    const custom = ShareSettings(
      width: 1101,
      height: 100,
      fps: 120,
      bitrateKbps: 80000,
      audio: true,
    );
    final s = custom.bounded(allowAudio: false);
    expect(
      (s.width, s.height, s.fps, s.bitrateKbps, s.audio),
      (1100, 180, 60, 16000, false),
    );
    expect(
      custom.bounded(allowAudio: true).capture('x').captureScreenAudio,
      isTrue,
    );
    const d = ShareSettings();
    expect(d.downscale((1920, 1080)), 1.5);
    expect(d.downscale((1080, 1920)), 1.5);
    expect(d.downscale((960, 960)), closeTo(1.333, 0.001));
    expect(d.downscale((800, 480)), 1);
    expect(d.downscale(null), 1);
  });

  test('Subscription gate isolates screen tracks, keeps old voice tracks', () {
    bool want(lk.TrackSource s, {bool picture = false, bool sound = false}) =>
        ScreenShareController.wantsTrack(
          source: s,
          kind:
              s == lk.TrackSource.screenShareVideo || s == lk.TrackSource.camera
              ? lk.TrackType.VIDEO
              : lk.TrackType.AUDIO,
          watch: picture,
          listen: sound,
        );
    expect(want(lk.TrackSource.microphone), isTrue);
    expect(want(lk.TrackSource.unknown), isTrue);
    expect(want(lk.TrackSource.screenShareAudio), isFalse);
    expect(want(lk.TrackSource.screenShareVideo), isFalse);
    expect(want(lk.TrackSource.screenShareVideo, picture: true), isTrue);
    expect(want(lk.TrackSource.screenShareAudio, picture: true), isFalse);
    expect(
      want(lk.TrackSource.screenShareAudio, picture: true, sound: true),
      isTrue,
    );
    expect(want(lk.TrackSource.camera, picture: true, sound: true), isFalse);
  });

  test(
    'View leases expire after a crash or channel departure, no duplicates',
    () {
      final v = ViewerLeases();
      v.mark('a', 100, watching: true);
      v.mark('a', 4000, watching: true);
      v.mark('b', 4000, watching: true);
      expect(v.count, 2);
      expect(v.prune(9000, ['a']), isTrue);
      expect(v.count, 1);
      expect(v.prune(16000, ['a']), isFalse);
      expect(v.prune(17000, ['a']), isTrue);
      expect(v.count, 0);
      v.mark('c', 18000, watching: true);
      v.mark('c', 18010, watching: false);
      expect(v.count, 0);
    },
  );

  test(
    'Short spikes do not interrupt voice or cause repeated rate changes',
    () {
      final b = VoiceFirstBudget();
      const limits = ShareSettings();
      const ok = NetworkMetricsSnapshot(rttMs: 25);
      const bad = NetworkMetricsSnapshot(packetLossPercent: 11);
      b.sample(ok);
      b.sample(bad);
      b.sample(ok);
      expect(b.state, VideoBudget.normal);
      expect(b.plan(limits, (2560, 1440), 0).active, isFalse);
      b.sample(bad);
      expect(b.sample(bad), isTrue);
      expect(b.state, VideoBudget.reduced);
      final low = b.plan(limits, (2560, 1440), 1);
      expect(
        (low.active, low.bitrate, low.fps, low.scale),
        (true, 800000, 12, 2.0),
      );
      expect(b.sample(bad), isTrue);
      expect(b.state, VideoBudget.paused);
      final paused = b.plan(limits, (2560, 1440), 1);
      expect(paused.active, isFalse);
      expect(ShareSenderPatch(paused, sound: true).toMap(), {
        'encodings': [
          {'active': false},
        ],
      });
      for (int i = 0; i < 5; i++) {
        b.sample(ok);
      }
      expect(b.state, VideoBudget.paused);
      b.sample(const NetworkMetricsSnapshot());
      expect(b.state, VideoBudget.paused);
      b.sample(ok);
      expect(b.state, VideoBudget.reduced);
      for (int i = 0; i < 6; i++) {
        b.sample(ok);
      }
      expect(b.state, VideoBudget.normal);
      expect(b.rate(limits), 2500);
    },
  );

  test('Presentation sound does not conceal a stalled microphone', () {
    final reports = [
      rtc.StatsReport('mic', 'media-source', 0, {'trackIdentifier': 'voice'}),
      rtc.StatsReport('mic-tx', 'outbound-rtp', 0, {'mediaSourceId': 'mic'}),
      rtc.StatsReport('game', 'media-source', 0, {
        'trackIdentifier': 'app-audio',
      }),
      rtc.StatsReport('game-tx', 'outbound-rtp', 0, {'mediaSourceId': 'game'}),
      rtc.StatsReport('echo', 'remote-inbound-rtp', 0, {'localId': 'game-tx'}),
      rtc.StatsReport('game-rx', 'inbound-rtp', 0, {
        'trackIdentifier': 'app-audio-rx',
      }),
      rtc.StatsReport('transport', 'candidate-pair', 0, {}),
    ];
    expect(
      RtcNetworkMonitor.withoutSharedAudio(reports, {
        'app-audio',
        'app-audio-rx',
      }).map((r) => r.id),
      ['mic', 'mic-tx', 'transport'],
    );
  });

  test('Video meter uses changing bytes and active source dimensions only', () {
    final meter = ScreenShareMeter();
    void read(double time, int bytes) => meter.read(
      [
        [
          rtc.StatsReport('source', 'media-source', time, {
            'kind': 'video',
            'width': 1920,
            'height': 1080,
          }),
          rtc.StatsReport('up', 'outbound-rtp', time, {
            'kind': 'video',
            'bytesSent': bytes,
            'frameWidth': 1280,
            'frameHeight': 720,
            'framesPerSecond': 30,
          }),
          rtc.StatsReport('mic', 'outbound-rtp', time, {
            'kind': 'audio',
            'bytesSent': bytes,
          }),
          rtc.StatsReport('in', 'inbound-rtp', time, {
            'kind': 'video',
            'bytesReceived': bytes * 2,
            'framesDropped': 4,
          }),
        ],
      ],
      sending: true,
      receiving: true,
    );
    read(1000000, 300);
    expect(meter.last.containsKey('videoSendKbps'), isFalse);
    read(2000000, 125300);
    expect(meter.source, (1920, 1080));
    expect(meter.last, {
      'videoSendKbps': 1000,
      'videoRecvKbps': 2000,
      'videoHeight': 720,
      'videoWidth': 1280,
      'videoDrops': 4,
      'videoFps': 30,
    });
    read(3000000, 0);
    expect(meter.last.containsKey('videoSendKbps'), isFalse);
    read(4000000, 0);
    expect(meter.last['videoSendKbps'], 0);
    expect(meter.last.containsKey('videoWidth'), isFalse);
    meter.clear();
    expect(meter.last, isEmpty);
    expect(meter.source, isNull);
  });

  test('An old picker cannot initiate capture after leaving the room', () async {
    final controller = ScreenShareController();
    addTearDown(controller.dispose);
    await controller.start(const ShareSettings(audio: true), sourceId: 'x');
    expect(controller.sharing, isFalse);
    expect(controller.sendingShareAudio, isFalse);
    expect(controller.error, isNotNull);
    await controller.watch('stale');
    expect(controller.watching, isFalse);
    expect(controller.video, isNull);
  });
}
