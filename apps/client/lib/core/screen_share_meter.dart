import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

/// Reuses the one-second WebRTC reports already collected for the voice link.
/// Neither window names nor frame data are inspected or retained.
class ScreenShareMeter {
  final _previous = <String, (double, double)>{};
  Map<String, int> last = const {};
  (int, int)? source;
  void clear() {
    source = null;
    _previous.clear();
    last = const {};
  }

  void read(
    List<List<rtc.StatsReport>> connections, {
    required bool sending,
    required bool receiving,
  }) {
    final next = <String, (double, double)>{};
    final sample = <String, int>{};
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
        next[key] = (counter.toDouble(), item.timestamp);
        if (prev != null && counter >= prev.$1) {
          final elapsed = item.timestamp - prev.$2;
          if (elapsed > 0 && elapsed < 5000000) {
            final field = up ? 'videoSendKbps' : 'videoRecvKbps';
            sample[field] =
                (sample[field] ?? 0) +
                ((counter - prev.$1) * 8000 / elapsed).round();
          }
        }
        // WebRTC retains the last frame size of a retired SSRC for several
        // samples. Do not use it to size or report a newly started share.
        if ((up || !sending) && prev != null && counter > prev.$1) {
          if (number(v['frameWidth']) case final w?) sample['videoWidth'] = w;
          if (number(v['frameHeight']) case final h?) sample['videoHeight'] = h;
          if (number(v['framesPerSecond']) case final fps?) {
            sample['videoFps'] = fps;
          }
        }
        if (!up && number(v['framesDropped']) != null) {
          sample['videoDrops'] = number(v['framesDropped'])!;
        }
      }
    }
    _previous
      ..clear()
      ..addAll(next);
    last = sample;
  }
}
