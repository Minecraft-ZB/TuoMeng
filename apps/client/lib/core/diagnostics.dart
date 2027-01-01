import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'models.dart';

part 'diagnostic_fields.dart';
part 'diagnostic_journal.dart';

typedef DiagnosticUpload =
    Future<Map<String, dynamic>> Function(Map<String, Object?> body);
typedef MonitorLink = Future<Uri> Function();

/// Only closed, typed fields may enter the journal. Authentication is supplied
/// by the live lobby, never serialized, and never used to report its own errors.
class Diagnostics extends ChangeNotifier {
  Diagnostics._(this._profile);

  static Diagnostics? instance;
  static final _random = Random.secure();
  static String? trace() => instance?.enabled == true
      ? List.generate(
          8,
          (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join()
      : null;
  static void event(
    String kind,
    Map<String, Object?> data, {
    String level = 'info',
  }) {
    instance?.record(kind, data, level: level);
  }

  static final _warnings = <String,DateTime>{};
  static void issue(String reason,Object error) {
    if (instance?.enabled!=true) return;
    final now=DateTime.now();
    final last=_warnings[reason];
    if(last!=null && now.difference(last)<const Duration(minutes:1)) return;
    _warnings[reason]=now;
    event('app.error',{'phase':'failed','code':code(error),'reason':reason},level:'warn');
  }

  static String code(Object? error) => _errorCode(error);
  static String operation(Uri uri) => _operation(uri.pathSegments);
  static String _digest(String s) =>
      sha256.convert(utf8.encode(s)).toString().substring(0, 24);

  static void start(String profile) {
    final d = instance = Diagnostics._(_digest(profile));
    d.record('app.start', const {'phase': 'start'});
    unawaited(d._initialize());
  }

  @visibleForTesting
  static Future<Diagnostics> forTesting(
    Directory directory, {
    String version = '0.3.9',
    Duration heartbeat = const Duration(seconds: 45),
  }) async {
    final d = Diagnostics._('test');
    d._period = heartbeat;
    await d._initialize(testRoot: directory, testVersion: version);
    return d;
  }

  final String _profile;
  final _boot = const Uuid().v4().replaceAll('-', '').substring(0, 16);
  final _clock = Stopwatch()..start();
  final _pending = <Map<String, dynamic>>[];
  final _beforeLogin = <Map<String, dynamic>>[];
  static const _max = 3000;
  int _seq = 0;
  int _session = 0;
  int _failures = 0;
  int _skipped = 0;
  String? _scope;
  String _device = '';
  String _version = '';
  bool _ready = false;
  bool _enabled = true;
  bool _monitor = false;
  bool _flushing = false;
  bool _active = false;
  bool _urgent = false;
  bool _disposed = false;
  _Journal? _journal;
  Timer? _timer;
  Timer? _heartbeat;
  Duration _period = const Duration(seconds: 45);
  String lifecycle = 'resumed';
  bool connected = false;

  void reportLifecycle() {
    record('app.lifecycle', {
      'phase': lifecycle,
      'background':
          lifecycle == 'paused' ||
          lifecycle == 'hidden' ||
          lifecycle == 'detached',
      'connected': connected,
    });
  }

  DiagnosticUpload? _upload;
  MonitorLink? _monitorLink;
  Future<void> _settings = Future.value();
  String get _preference => 'tuomeng.diagnostics.$_profile';
  String get device => _device.isEmpty ? '…' : _device.substring(0, 8);
  bool get ready => _ready;
  bool get enabled => _enabled;
  bool get monitor => _monitor && _monitorLink != null;
  bool get retrying => _failures > 0;
  DateTime? lastUpload;
  int call = 0;
  String route = 'unknown';

  Future<Uri?> monitorUri() async {
    final session = _session;
    if (!monitor) return null;
    final uri = await _monitorLink!();
    return session == _session && monitor ? uri : null;
  }

  Future<void> _initialize({Directory? testRoot, String? testVersion}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_preference) ?? true;
      final key = '$_preference.device';
      _device = prefs.getString(key) ?? '';
      if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(_device)) {
        _device = const Uuid().v4().replaceAll('-', '');
        await prefs.setString(key, _device);
      }
      _version = testVersion ?? (await PackageInfo.fromPlatform()).version;
      if (!_validVersion(_version)) throw const FormatException();
      final root = testRoot ?? await getApplicationSupportDirectory();
      _journal = _Journal(
        Directory(p.join(root.path, 'diagnostics', _profile)),
      );
      if (_disposed) return;
      _ready = true;
      if (_enabled) {
        _open();
      } else {
        _beforeLogin.clear();
        _journal!.clear();
      }
    } catch (_) {
      _enabled = false;
      _beforeLogin.clear();
    }
    _notify();
  }

  /// Replace the transport on token rotation, without reloading the journal.
  /// The scope digest stays on disk. Only a random installation tag is sent.
  void bind(
    String server,
    String account,
    DiagnosticUpload upload, {
    required bool monitor,
    required MonitorLink monitorLink,
  }) {
    final target = Uri.tryParse(server);
    if (_disposed ||
        account.isEmpty ||
        target == null ||
        !target.isScheme('https') ||
        target.host.isEmpty ||
        target.userInfo.isNotEmpty) {
      unbind();
      return;
    }
    final scope = _digest('$server\n$account');
    final changed = _scope != scope;
    if (_scope != null && changed) unbind();
    final refresh = _monitor != monitor;
    _scope = scope;
    _monitor = monitor;
    _monitorLink = monitorLink;
    _upload = upload;
    if (changed) {
      _open();
      record('account.session', const {'phase': 'signedIn'});
    }
    if (changed || refresh) _notify();
  }

  void unbind() {
    if (_scope == null) return;
    record('account.session', const {'phase': 'signedOut'});
    _reset();
    _scope = null;
    _upload = null;
    _monitorLink = null;
    _monitor = false;
    _notify();
  }

  void _reset() {
    _heartbeat?.cancel();
    _heartbeat = null;
    _journal?.persist();
    _timer?.cancel();
    _timer = null;
    _session++;
    _flushing = false;
    _active = false;
    _pending.clear();
    _beforeLogin.clear();
    _failures = 0;
    _skipped = 0;
    lastUpload = null;
  }

  Future<void> setEnabled(bool value) async {
    if (!_ready || value == _enabled || _disposed) return;
    _enabled = value;
    if (!value) {
      _reset();
      _journal!.clear();
    } else {
      _open();
    }
    _notify();
    _settings = _settings
        .then((_) async {
          final prefs = await SharedPreferences.getInstance();
          if (!await prefs.setBool(_preference, value)) {
            throw const FileSystemException();
          }
        })
        .catchError((_) {
          if (!_disposed && value == _enabled) {
            _enabled = false;
            _ready = false;
            _reset();
            _journal!.clear();
            _notify();
          }
        });
    await _settings;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void record(String kind, Map<String, Object?> data, {String level = 'info'}) {
    if (!_enabled || _disposed || !_kinds.contains(kind)) return;
    if (kind == 'api.request' && level == 'info' && data['method'] == 'GET' &&
        ((data['status'] as num?) ?? 500) < 400 &&
        ((data['durationMs'] as num?) ?? 0) < 500) {
      return;
    }
    final seq = ++_seq;
    final entry = <String, dynamic>{
      'id': '${_boot}_$seq',
      'at': DateTime.now().millisecondsSinceEpoch,
      'level': const {'error', 'warn'}.contains(level) ? level : 'info',
      'kind': kind,
      'data': _filter({
        'seq': seq,
        'uptimeMs': _clock.elapsedMilliseconds,
        if (call > 0 &&
            (kind.startsWith('voice.') || kind.startsWith('audio.')))
          'call': call,
        if (_skipped > 0) 'skipped': _skipped,
        ...data,
      }),
    };
    _skipped = 0;
    if (!_active) {
      if (_beforeLogin.length >= 160) {
        _beforeLogin.removeAt(0);
        _skipped++;
      }
      _beforeLogin.add(entry);
      return;
    }
    _enqueue(entry);
    _schedule(soon: level != 'info');
  }

  void _enqueue(Map<String, dynamic> entry) {
    final row = {...entry, 'version': _version};
    _pending.add(row);
    _journal!.append(row);
    if (_pending.length > _max) {
      _pending.removeAt(0);
      _skipped++;
    }
  }

  void _open() {
    final scope = _scope;
    if (!_ready || !_enabled || scope == null || _disposed) return;
    final session = ++_session;
    _journal!.open(scope, (restored) {
      if (_disposed || session != _session) return;
      _active = true;
      _heartbeat = Timer.periodic(_period, (_) => reportLifecycle());
      _pending.addAll(restored);
      for (final e in _beforeLogin) {
        _enqueue(e);
      }
      _beforeLogin.clear();
      _schedule(soon: true);
    });
  }

  void _schedule({bool soon = false}) {
    if (_flushing || _disposed || !_enabled || !_active || _pending.isEmpty) {
      return;
    }
    if (_timer != null && (!soon || _failures > 0 || _urgent)) return;
    _timer?.cancel();
    _urgent = soon;
    final seconds = _failures > 0
        ? min(60, 2 << min(5, _failures))
        : (soon ? 1 : 8);
    _timer = Timer(Duration(seconds: seconds), () => unawaited(flush()));
  }

  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    _journal?.persist();
    if (_flushing || _disposed || !_enabled || !_active || _pending.isEmpty) {
      return;
    }
    final session = _session;
    _flushing = true;
    final version = _pending.first['version'];
    final entries = <Map<String, dynamic>>[];
    var size = 512;
    for (final item in _pending.take(32)) {
      if (item['version'] != version) break;
      final copy = {...item}..remove('version');
      size += utf8.encode(jsonEncode(copy)).length + 1;
      if (size > 96 * 1024) break;
      entries.add(copy);
    }
    try {
      final reply = await _upload!({
        'device': _device,
        'platform': Platform.operatingSystem,
        'version': version,
        'events': entries,
      }).timeout(const Duration(seconds: 10));
      if (_disposed || session != _session) return;
      if (reply['ok'] != true) throw const FormatException();
      final ack = entries.last['id'] as String;
      final until = _pending.indexWhere((e) => e['id'] == ack);
      if (until >= 0) _pending.removeRange(0, until + 1);
      _journal!.persist(ack: ack);
      if (reply['monitor'] is bool) _monitor = reply['monitor'] == true;
      _failures = 0;
      lastUpload = DateTime.now();
    } catch (_) {
      if (_disposed || session != _session) return;
      _failures++;
    } finally {
      if (!_disposed && session == _session) {
        _flushing = false;
        _schedule(soon: _pending.isNotEmpty);
        _notify();
      }
    }
  }

  @visibleForTesting
  Future<void> settle() async {
    await _journal?.disk;
    _journal?.persist();
    await _journal?.disk;
  }

  @override
  void dispose() {
    _disposed = true;
    _reset();
    _upload = null;
    _monitorLink = null;
    if (identical(instance, this)) instance = null;
    super.dispose();
  }
}
