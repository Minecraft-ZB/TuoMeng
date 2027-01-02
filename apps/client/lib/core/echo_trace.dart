import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'diagnostics.dart';

typedef EchoPost = Future<Map<String, dynamic>> Function(Map<String, Object?>);

/// Only attached for the operator on a packaged Windows service. The native
/// side never opens another input, and stops itself if polling stops.
class EchoTracePump {
  EchoTracePump(
    this.source,
    this.sender,
    this.post,
    this.people, {
    this.control = _control,
    this.take = _take,
    this.emit = Diagnostics.event,
  }) {
    source.addListener(sync);
    sync();
  }

  final Listenable source;
  final String? Function() sender;
  final EchoPost post;
  final int Function() people;
  final Future<bool> Function(int) control;
  final Future<Object?> Function() take;
  final void Function(String, Map<String, Object?>, {String level}) emit;
  int _accepted = 0;

  // Emit fixed labels only. No body, identifiers, credentials or exception text.
  void _report(String phase, String reason, [Object? error]) {
    emit(
      error == null ? 'audio.state' : 'audio.issue',
      {
        'category': 'microphone',
        'operation': 'upload',
        'phase': phase,
        'reason': reason,
        'count': _accepted,
        if (error != null) 'code': Diagnostics.code(error),
      },
      level: error == null ? 'info' : 'warn',
    );
  }

  static Future<bool> _control(int value) async =>
      await const MethodChannel(
        'tuomeng/windows_shell',
      ).invokeMethod<bool>('echoTrace', value) ??
      false;
  static Future<Object?> _take() => const MethodChannel(
    'tuomeng/windows_audio',
  ).invokeMethod('takeEchoTrace');

  Timer? _timer;
  bool _busy = false, _disposed = false;
  String? _sender, _id, _announced;
  int _epoch = 0, _beginAt = 0, _lastAudio = 0;

  void sync() {
    final next = _disposed ? null : sender();
    if (next == _sender) return;
    _stop();
    _sender = next;
    if (next == null) return;
    _timer = Timer.periodic(const Duration(milliseconds: 400), (_) => poll());
    unawaited(poll());
  }

  Future<void> _ignore(Future<Object?> Function() call) async {
    try {
      await call();
    } catch (_) {
      // Never log bodies or serialize the queue as an ordinary retry.
    }
  }

  void _stop() {
    ++_epoch;
    _timer?.cancel();
    _timer = null;
    final id = _id;
    _id = _sender = null;
    if (id == null) return;
    unawaited(_ignore(() => control(0)));
    unawaited(_ignore(() => post({'op': 'stop', 'id': id})));
  }

  int get _now => DateTime.now().millisecondsSinceEpoch;

  @visibleForTesting
  Future<void> poll() async {
    if (_busy || _disposed || _sender == null) return;
    if (sender() != _sender) {
      sync();
      return;
    }
    final epoch = _epoch;
    bool live() => epoch == _epoch && !_disposed && sender() == _sender;
    _busy = true;
    var stage = 'verify';
    try {
      if (_id == null) {
        if (_now < _beginAt) return;
        _accepted = 0;
        final reply = await post({'op': 'start'});
        if (!live()) return;
        final id = reply['id'];
        if (id is! String || !RegExp(r'^[a-f0-9]{24}$').hasMatch(id)) {
          throw const FormatException();
        }
        _id = id;
        stage = 'notification';
        final enabled = await control(_announced == _sender ? 2 : 1);
        if (!live()) return;
        if (!enabled) throw StateError('notification');
        _announced = _sender;
        _lastAudio = _now;
        return;
      }
      stage = 'capture';
      final data = await take();
      if (!live()) return;
      if (data == true && _now - _lastAudio < 6000) return;
      if (data is! Map) throw StateError('no frames');
      stage = 'processing';
      // The Windows engine can return read-only external typed data.
      // Encode the borrowed bytes directly. Never write into an engine buffer.
      final audio = data['audio'] as Uint8List;
      final flags = data['flags'] as Uint8List;
      if (audio.length != 24000 || flags.length != 100) {
        throw const FormatException();
      }
      final body = <String, Object?>{
        'op': 'chunk',
        'id': _id,
        'at': _now - (data['age'] as int),
        'members': people(),
        for (final k in ['seq', 'capture', 'render', 'delay', 'margin', 'gain'])
          k: data[k] as int,
        'audio': base64Encode(audio),
        'flags': base64Encode(flags),
      };
      _lastAudio = _now;
      stage = 'network';
      final confirmation = await post(body);
      if (!live()) return;
      if (confirmation['ok'] != true) throw const FormatException();
      ++_accepted;
      if (_accepted == 1 || _accepted % 60 == 0) _report('success', 'capture');
    } catch (error) {
      if (live()) {
        _report('failed', stage, error);
        // Leave voice alone if diagnostics are unavailable or congested.
        _beginAt = _now + 15000;
        _stop();
        sync();
      }
    } finally {
      _busy = false;
      if (!_disposed && epoch == _epoch && sender() != _sender) sync();
    }
  }

  void dispose() {
    _disposed = true;
    source.removeListener(sync);
    _stop();
  }
}
