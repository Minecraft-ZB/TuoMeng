import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

/// Reuses the one-second WebRTC reports already collected for the voice link.
/// Neither window names nor frame data are inspected or retained.
typedef SharePicture = ({int width, int height, int? fps});

class ScreenShareMeter {
  int activeLayers = 0;
  SharePicture? send, recv;
  final _previous = <String, (double, double, int?)>{};
  Map<String, int> last = const {};
  (int, int)? source;
  void clear() {
    source = null;
    send = recv = null;
    activeLayers = 0;
    _previous.clear();
    last = const {};
  }

  void read(
    List<List<rtc.StatsReport>> connections, {
    required bool sending,
    required bool receiving,
  }) {
    final next = <String, (double, double, int?)>{};
    final sample = <String, int>{};
    send = recv = null;
    activeLayers = 0;
    int? number(dynamic value) =>
        value is num && value.isFinite && value >= 0 ? value.round() : null;
    for (final (index, list) in connections.indexed) {
      final sources = {for (final entry in list) entry.id: entry.values};
      for (final item in list) {
        final v = item.values;
        if ((v['kind'] ?? v['mediaType']) != 'video') continue;
        if (item.type == 'media-source' && sending) {
          final w = number(v['width']), h = number(v['height']);
          if (w != null && h != null && w > 0 && h > 0) source = (w, h);
        }
        final up = item.type == 'outbound-rtp';
        if (!(up && sending || item.type == 'inbound-rtp' && receiving)) {
          continue;
        }
        final codec = sources[v['codecId']]?['mimeType'];
        if (codec == 'video/rtx' ||
            codec == 'video/red' ||
            codec == 'video/ulpfec') {
          continue;
        }
        final counter = number(v[up ? 'bytesSent' : 'bytesReceived']);
        if (counter == null || !item.timestamp.isFinite) continue;
        final key = '$index/${item.id}/${v['ssrc']}';
        final prev = _previous[key];
        final frameCount = number(v[up ? 'framesEncoded' : 'framesDecoded']);
        int? fps = number(v['framesPerSecond']);
        next[key] = (counter.toDouble(), item.timestamp, frameCount);
        if (prev != null && counter >= prev.$1) {
          final elapsed = item.timestamp - prev.$2;
          if (elapsed > 0 && elapsed < 5000000) {
            final oldFrames = prev.$3;
            if (frameCount != null &&
                oldFrames != null &&
                frameCount >= oldFrames) {
              fps ??= ((frameCount - oldFrames) * 1000000 / elapsed).round();
            }
            final field = up ? 'videoSendKbps' : 'videoRecvKbps';
            sample[field] =
                (sample[field] ?? 0) +
                ((counter - prev.$1) * 8000 / elapsed).round();
          }
        }
        // WebRTC retains the last frame size of a retired SSRC for several
        // samples. Do not use it to size or report a newly started share.
        if (prev != null && counter > prev.$1) {
          if (up) activeLayers++;
          final w = number(v['frameWidth']), h = number(v['frameHeight']);
          if (w != null && h != null) {
            final picture = (width: w, height: h, fps: fps);
            if (up) {
              if (send == null || w > send!.width) send = picture;
            } else {
              recv = picture;
            }
          }
        }
        if (!up && number(v['framesDropped']) != null) {
          sample['videoDrops'] = number(v['framesDropped'])!;
        }
      }
    }
    final picture = sending ? send : recv;
    if (picture != null) {
      sample['videoWidth'] = picture.width;
      sample['videoHeight'] = picture.height;
      if (picture.fps case final fps?) sample['videoFps'] = fps;
    }
    _previous
      ..clear()
      ..addAll(next);
    last = sample;
  }
}
