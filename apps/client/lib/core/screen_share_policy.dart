import 'dart:math' as math;

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'models.dart';

/// User limits, not a request to stretch the source or force a constant rate.
class ShareSettings {
  const ShareSettings({
    this.width = 1280,
    this.height = 720,
    this.fps = 30,
    this.bitrateKbps = 2500,
    this.audio = false,
  });

  final int width;
  final int height;
  final int fps;
  final int bitrateKbps;
  final bool audio;

  ShareSettings bounded({required bool allowAudio}) => ShareSettings(
    width: width.clamp(320, 1920) & ~1,
    height: height.clamp(180, 1080) & ~1,
    fps: fps.clamp(5, 60),
    bitrateKbps: bitrateKbps.clamp(150, 16000),
    audio: audio && allowAudio,
  );

  // The authenticated backup accepts 512 KiB/s per upstream socket.
  // Leave room for the microphone, repair packets, audio and transport.
  // Keep the requested size, frame rate and viewer layers independent.
  static const backupVideoKbps = 3000;
  ShareSettings forTransport({required bool backup}) =>
      !backup || bitrateKbps <= backupVideoKbps ? this : ShareSettings(
        width: width, height: height, fps: fps,
        bitrateKbps: backupVideoKbps, audio: audio,
      );

  // The requested bitrate caps all VP8 streams together. With small images
  // or little bandwidth there is no room for three useful renditions.
  int get layerCount => width >= 960 && height >= 540 && bitrateKbps >= 1100
      ? 3
      : width >= 640 && height >= 360 && bitrateKbps >= 550
      ? 2
      : 1;

  // WebRTC accepts transport priority on the first RID only. Marking
  // h/f too makes AddTransceiver reject the entire simulcast sender.
  lk.VideoEncoding _encoding(int rate, {required bool first}) =>
      lk.VideoEncoding(
        maxFramerate: fps,
        maxBitrate: rate,
        bitratePriority: first ? lk.Priority.veryLow : lk.Priority.low,
        networkPriority: first ? lk.Priority.veryLow : lk.Priority.low,
      );

  lk.ScreenShareCaptureOptions capture(String? sourceId) =>
      lk.ScreenShareCaptureOptions(
        sourceId: sourceId,
        maxFrameRate: fps.toDouble(),
        captureScreenAudio: audio,
        params: lk.VideoParameters(
          dimensions: lk.VideoDimensions(width, height),
        ),
      );

  lk.VideoPublishOptions get publish {
    final rates = layerRates(bitrateKbps * 1000, layerCount);
    return lk.VideoPublishOptions(
      videoCodec: 'vp8',
      simulcast: layerCount > 1,
      backupVideoCodec: const lk.BackupVideoCodec(enabled: false),
      degradationPreference: lk.DegradationPreference.balanced,
      screenShareEncoding: _encoding(rates.last, first: rates.length == 1),
      screenShareSimulcastLayers: [
        for (int i = 0; i < rates.length - 1; i++)
          lk.VideoParameters(
            dimensions: lk.VideoDimensions(
              width >> (rates.length - 1 - i),
              height >> (rates.length - 1 - i),
            ),
            encoding: _encoding(rates[i], first: i == 0),
          ),
      ],
    );
  }

  double downscale((int, int)? source) {
    if (source == null || source.$1 <= 0 || source.$2 <= 0) return 1.0;
    final long = math.max(source.$1, source.$2);
    final short = math.min(source.$1, source.$2);
    return math.max(
      1.0,
      math.max(long / math.max(width, height), short / math.min(width, height)),
    );
  }
}

enum ShareWatchQuality { auto, low, medium, high }

List<int> layerRates(int total, int count) {
  if (count == 1) return [total];
  final low = math.min(
    count == 3 ? 300000 : 480000,
    total ~/ (count == 3 ? 9 : 4),
  );
  if (count == 2) return [low, total - low];
  final mid = math.min(950000, total ~/ 4);
  return [low, mid, total - low - mid];
}

class SharedDesktop {
  const SharedDesktop({
    required this.id,
    required this.identity,
    required this.name,
  });
  final String id;
  final String identity;
  final String name;
}

/// Includes only listeners who actually opened the shared desktop. A crashed
/// receiver cannot leave a publisher streaming to nobody indefinitely.
class ViewerLeases {
  final _until = <String, int>{};
  int get count => _until.length;
  bool contains(String identity) => _until.containsKey(identity);

  // 0.4.2 flag 2 also means watching. A remote path must never determine
  // another listener's quality; that peer selects its own SFU layer.
  void mark(String id, int nowMs, {required bool watching}) {
    if (watching) {
      _until[id] = nowMs + 13000;
    } else {
      _until.remove(id);
    }
  }

  bool prune(int nowMs, Iterable<String> present) {
    final old = count;
    _until.removeWhere(
      (key, lease) => nowMs >= lease || !present.contains(key),
    );
    return count != old;
  }

  void clear() => _until.clear();
}

enum VideoBudget { normal, reduced, paused }

/// A single latency spike must not flip screen sharing on/off. Congestion
/// always takes capacity from video first, then gives it back gradually.
class VoiceFirstBudget {
  VideoBudget state = VideoBudget.normal;
  int _red = 0, _amber = 0, _green = 0;
  double? _best;

  bool sample(NetworkMetricsSnapshot metrics) {
    final rtt = metrics.rttMs;
    final loss = metrics.packetLossPercent;
    final jitter = metrics.jitterMs;
    if (rtt == null && loss == null && jitter == null) return false;
    if (rtt != null && rtt > 0) _best = math.min(_best ?? rtt, rtt);
    final excess = (rtt ?? 0) - (_best ?? 0);
    final red =
        (rtt ?? 0) >= 550 ||
        excess >= 320 ||
        (loss ?? 0) >= 10 ||
        (jitter ?? 0) >= 125;
    final amber =
        red ||
        (rtt ?? 0) >= 260 ||
        excess >= 120 ||
        (loss ?? 0) >= 3 ||
        (jitter ?? 0) >= 65;
    _red = red ? _red + 1 : 0;
    _amber = amber ? _amber + 1 : 0;
    _green = (state == VideoBudget.paused ? !red : !amber) ? _green + 1 : 0;
    final old = state;
    if (_red >= 3) {
      state = VideoBudget.paused;
    } else if (state == VideoBudget.normal && _amber >= 2) {
      state = VideoBudget.reduced;
    } else if (state != VideoBudget.normal && _green >= 6) {
      state = state == VideoBudget.paused
          ? VideoBudget.reduced
          : VideoBudget.normal;
    }
    if (old != state) _green = 0;
    return old != state;
  }

  int rate(ShareSettings settings) => switch (state) {
    VideoBudget.normal => settings.bitrateKbps,
    VideoBudget.reduced => (settings.bitrateKbps ~/ 3).clamp(100, 800),
    VideoBudget.paused => 0,
  };

  ShareEncoding plan(ShareSettings settings, (int, int)? source, int viewers) {
    final s = settings;
    return (
      active: viewers > 0 && state != VideoBudget.paused,
      bitrate: math.max(100, rate(s)) * 1000,
      fps: state == VideoBudget.normal ? s.fps : math.min(s.fps, 12),
      scale: s.downscale(source),
    );
  }
}

typedef ShareEncoding = ({bool active, int bitrate, int fps, double scale});

/// Do not write the SSRC, layer configuration or any unrelated parameters
/// copied from a stale negotiation. Native flutter_webrtc merges this patch.
class ShareSenderPatch extends rtc.RTCRtpParameters {
  ShareSenderPatch(
    this.plan, {
    this.sound = false,
    this.soundEnabled = true,
    this.layers = 1,
  });
  final ShareEncoding plan;
  final bool sound;
  final bool soundEnabled;
  final int layers;
  @override
  Map<String, dynamic> toMap() {
    final rates = layerRates(plan.bitrate, layers);
    return {
      'encodings': [
        for (int i = 0; i < layers; i++)
          {
            'active': plan.active && (!sound || soundEnabled),
            if (!sound) ...{
              'maxBitrate': rates[i],
              'maxFramerate': plan.fps,
              'scaleResolutionDownBy': plan.scale * (1 << (layers - 1 - i)),
              if (i == 0) 'priority': 'very-low',
              if (i == 0) 'networkPriority': 'very-low',
            },
          },
      ],
    };
  }
}
