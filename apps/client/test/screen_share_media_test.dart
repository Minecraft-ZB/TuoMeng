import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/rtc_network_metrics.dart';
import 'package:tuomeng/core/screen_share.dart';
import 'package:tuomeng/core/screen_share_meter.dart';
import 'package:tuomeng/core/screen_share_flow.dart';
import 'package:tuomeng/core/screen_share_sound.dart';
import 'package:tuomeng/core/screen_share_policy.dart';

void main() {
  test('backup reserves voice bitrate without forcing 480p or low FPS', () {
    const hd = ShareSettings(width: 1920, height: 1080, fps: 60,
        bitrateKbps: 12000, audio: true);
    final backup = hd.forTransport(backup: true);
    expect((backup.width, backup.height, backup.fps), (1920, 1080, 60));
    expect(backup.bitrateKbps, 3000);
    expect(backup.audio, isTrue);
    expect(hd.forTransport(backup: false), same(hd));
    expect(const ShareSettings().forTransport(backup: true).bitrateKbps, 2500);
  });

  test('VP8 layers share the configured budget with one sender priority', () {
    const s = ShareSettings();
    expect(
      (s.width, s.height, s.fps, s.bitrateKbps, s.audio),
      (1280, 720, 30, 2500, false),
    );
    final options = s.publish;
    expect(options.simulcast, isTrue);
    expect(options.backupVideoCodec.enabled, isFalse);
    expect(options.videoCodec, 'vp8');
    final layers = options.screenShareSimulcastLayers;
    expect(layers.length, 2);
    expect(
      layers.first.encoding!.maxBitrate +
          layers.last.encoding!.maxBitrate +
          options.screenShareEncoding!.maxBitrate,
      2500000,
    );
    expect(options.screenShareEncoding!.maxFramerate, 30);
    expect(layers.first.encoding!.bitratePriority, lk.Priority.veryLow);
    expect(layers.last.encoding!.bitratePriority, lk.Priority.low);
    expect(options.screenShareEncoding!.networkPriority, lk.Priority.low);
    expect(s.capture('screen-A').deviceId, 'screen-A');
    expect(s.capture('screen-A').captureScreenAudio, isFalse);
  });

  test('An old relay observer cannot lower the uplink for others', () {
    final b = VoiceFirstBudget();
    const high = ShareSettings(
      width: 1920,
      height: 1080,
      fps: 60,
      bitrateKbps: 16000,
    );
    final c = ScreenShareController();
    addTearDown(c.dispose);
    c.restrictStream();
    expect(c.viaStream, isTrue);
    final plan = b.plan(high, (1920, 1080), 3);
    expect((plan.fps, plan.scale, plan.bitrate), (60, 1, 16000000));
    expect(c.watchQuality, ShareWatchQuality.auto);
    expect(
      const ShareSettings(width: 640, height: 360, bitrateKbps: 600).layerCount,
      2,
    );
    expect(const ShareSettings(bitrateKbps: 300).layerCount, 1);
    expect(b.plan(high, null, 0).active, isFalse);
  });
  test('Every RID is disabled when idle and scaled independently for 4K', () {
    const s = ShareSettings();
    final b = VoiceFirstBudget();
    final plan = b.plan(s, (3840, 2160), 1);
    final layers =
        ShareSenderPatch(plan, layers: 3).toMap()['encodings'] as List;
    expect(layers.map((e) => e['scaleResolutionDownBy']), [12, 6, 3]);
    expect(layers.map((e) => e['maxBitrate']).reduce((a, b) => a + b), 2500000);
    expect(layers.where((e) => e.containsKey('priority')), hasLength(1));
    final disabled =
        ShareSenderPatch(b.plan(s, null, 0), layers: 3).toMap()['encodings']
            as List;
    expect(disabled.map((e) => e['active']), [false, false, false]);
  });
  test(
    'Playback audio requires a server verified owner and capable receiver',
    () {
      final active = VoiceFirstBudget().plan(const ShareSettings(), null, 1);
      final muted = ShareSenderPatch(active, sound: true, soundEnabled: false);
      expect(muted.toMap()['encodings'].single['active'], isFalse);
      expect(supportsSeparateSound('{"shareVersion":2}'), isTrue);
      expect(supportsSeparateSound('{"screenShare":true}'), isFalse);
      expect(supportsSeparateSound(''), isFalse);
      expect(
        ownsSeparateSound('A', 'A.display-audio', '{"displayAudioOf":"A"}'),
        isTrue,
      );
      expect(
        ownsSeparateSound('A', 'A.display-audio', '{"displayAudioOf":"B"}'),
        isFalse,
      );
      expect(
        ownsSeparateSound('A', 'B.display-audio', '{"displayAudioOf":"A"}'),
        isFalse,
      );
      expect(ownsSeparateSound('A', 'A.display-audio', 'not-json'), isFalse);
    },
  );
  test(
    'Viewing drops do not affect upload. Uplink pressure does not lower viewing.',
    () {
      final f = ScreenShareFlow();
      const v = VideoBudget.normal;
      const quality = ShareWatchQuality.auto;
      void read(int n, {double up = 0, int missing = 0}) {
        f.sample(
          [
            [
              rtc.StatsReport('in', 'inbound-rtp', n * 1e6, {
                'kind': 'video',
                'packetsReceived': n * 100,
                'packetsLost': missing,
                'framesDecoded': n*4,
              }),
              rtc.StatsReport('up', 'remote-inbound-rtp', n * 1e6, {
                'kind': 'video',
                'fractionLost': up,
              }),
            ],
          ],
          sending: true,
          receiving: true,
        );
      }

      read(1);
      read(2, missing: 5);
      expect(f.quality(quality, v), lk.VideoQuality.HIGH);
      read(3, missing: 10);
      expect(f.quality(quality, v), lk.VideoQuality.MEDIUM);
      expect(f.quality(ShareWatchQuality.high, v), lk.VideoQuality.HIGH);
      expect(f.limitSender, isFalse);
      read(4, missing: 30);
      read(5, missing: 50);
      expect(f.quality(ShareWatchQuality.high, v), lk.VideoQuality.HIGH);
      expect(f.quality(ShareWatchQuality.medium,v),lk.VideoQuality.MEDIUM);
      expect(f.quality(quality, v), lk.VideoQuality.LOW);
      for (int n = 6; n <= 17; n++) {
        read(n, missing: 50, up: 0.15);
      }
      expect(f.limitSender, isTrue);
      expect(f.quality(quality, v), lk.VideoQuality.HIGH);
      expect(
        f
            .protectSender(
              VoiceFirstBudget().plan(const ShareSettings(), null, 1),
            )
            .bitrate,
        700000,
      );
      expect(f.quality(quality, VideoBudget.reduced), lk.VideoQuality.LOW);
    },
  );

  test('Relay losses with smooth video do not pin HD to the bottom layer',(){
    final f=ScreenShareFlow();
    var time=0,frames=0,freezes=0;
    void sample(int decoded,{bool freeze=false}){
      time++;
      frames+=decoded;
      if(freeze)freezes++;
      f.sample([[
        rtc.StatsReport('v','inbound-rtp',time*1e6,{
          'kind':'video',
          'packetsReceived':time*36,
          'packetsLost':time*9,
          'framesDecoded':frames,
          'framesDropped':0,
          'freezeCount':freezes,
        })
      ]],sending:false,receiving:true);
    }
    const v=VideoBudget.normal;
    const auto=ShareWatchQuality.auto;
    for(int i=0;i<20;i++){sample(26);}
    expect(f.quality(auto,v),lk.VideoQuality.HIGH);
    sample(3,freeze:true);
    sample(0);
    expect(f.quality(auto,v),lk.VideoQuality.MEDIUM);
    expect(f.quality(ShareWatchQuality.high,v),lk.VideoQuality.HIGH);
    for(int i=0;i<6;i++){sample(25);}
    expect(f.quality(auto,v),lk.VideoQuality.HIGH);
    expect(f.quality(ShareWatchQuality.high,VideoBudget.reduced),lk.VideoQuality.LOW);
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

  test(
    'Simulcast meter sums traffic but reports largest live picture, separate sender and receiver',
    () {
      final m = ScreenShareMeter();
      void read(int n) {
        rtc.StatsReport layer(
          String id,
          int width,
          int height,
          int frames,
          int bytes, {
          bool up = true,
        }) =>
            rtc.StatsReport(id, up ? 'outbound-rtp' : 'inbound-rtp', n * 1e6, {
              'kind': 'video',
              'frameWidth': width,
              'frameHeight': height,
              if (up) ...{
                'framesEncoded': frames * n,
                'bytesSent': bytes * n,
              } else ...{
                'framesDecoded': frames * n,
                'bytesReceived': bytes * n,
              },
            });
        m.read(
          [
            [
              layer('h', 1280, 720, 30, 175000),
              layer('m', 640, 360, 25, 50000),
              layer('l', 320, 180, 20, 25000),
              layer('rx', 640, 360, 15, 75000, up: false),
            ],
          ],
          sending: true,
          receiving: true,
        );
      }

      read(1);
      read(2);
      expect(m.activeLayers, 3);
      expect(m.send, (width: 1280, height: 720, fps: 30));
      expect(m.recv, (width: 640, height: 360, fps: 15));
      expect(m.last['videoSendKbps'], 2000);
      expect(m.last['videoRecvKbps'], 600);
    },
  );

  test(
    'An old picker cannot initiate capture after leaving the room',
    () async {
      final controller = ScreenShareController();
      addTearDown(controller.dispose);
      await controller.start(const ShareSettings(audio: true), sourceId: 'x');
      expect(controller.sharing, isFalse);
      expect(controller.sendingShareAudio, isFalse);
      expect(controller.error, isNotNull);
      await controller.watch('stale');
      expect(controller.watching, isFalse);
      expect(controller.video, isNull);
    },
  );
}
