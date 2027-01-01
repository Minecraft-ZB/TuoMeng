import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;

// One authorized stream per visible workspace. Chat and the member list
// share it. Its lines are invalidations only, never a source of content.
class SpaceEvents {
  SpaceEvents(this._url, this._token);
  final Uri _url;
  final String _token;
  final _bus = StreamController<String>.broadcast();
  Stream<String> get changes => _bus.stream;
  http.Client? _client;
  int _failures = 0;
  bool connected = false;
  Timer? _later;
  Future<void> start() async {
    if (_bus.isClosed || _client != null) return;
    final client = _client = http.Client();
    try {
      final request = http.Request('GET', _url)
        ..followRedirects = false
        ..headers['Authorization'] = 'Bearer $_token'
        ..headers['Accept'] = 'text/event-stream';
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200 ||
          !(response.headers['content-type'] ?? '').startsWith(
            'text/event-stream',
          )) {
        return;
      }
      await for (final line
          in response.stream
              .timeout(const Duration(seconds: 38))
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (_bus.isClosed) return;
        if (!line.startsWith('data: ')) continue;
        final notice = line.substring(6);
        if (notice == 'ready') {
          _failures = 0;
          connected = true;
        }
        if (notice == 'ready' ||
            notice == 'space' ||
            notice.startsWith('chat/')) {
          _bus.add(notice);
        }
      }
    } catch (_) {
      // A broken push connection immediately falls back to polling.
    } finally {
      client.close();
      _client = null;
      connected = false;
      if (!_bus.isClosed) {
        _bus.add('offline');
        _later = Timer(
          Duration(seconds: 1 << (++_failures).clamp(1, 6)),
          start,
        );
      }
    }
  }

  void dispose() {
    _later?.cancel();
    unawaited(_bus.close());
    _client?.close();
  }
}
