part of 'diagnostics.dart';

/// Ordered writes rotate two bounded files. Acknowledgements are appended
/// only after the server responds. Lost replies are safe to replay by ID.
class _Journal {
  _Journal(this.dir);

  static const _limit = 768 * 1024;
  static final _name = RegExp(r'^[a-f0-9]{24}\.(log|previous)$');
  final Directory dir;
  final _buffer = <Map<String, dynamic>>[];
  Future<void> disk = Future.value();
  Timer? _timer;
  String? _scope;

  void _queue(Future<void> Function() work) {
    disk = disk.then((_) => work()).catchError((_) {});
  }

  Future<void> _prune({String? keep}) async {
    if (!await dir.exists()) return;
    await for (final item in dir.list(followLinks: false)) {
      final name = p.basename(item.path);
      if (item is File &&
          _name.hasMatch(name) &&
          (keep == null || !name.startsWith(keep))) {
        await item.delete();
      }
    }
  }

  void clear() {
    _timer?.cancel();
    _timer = null;
    _buffer.clear();
    _scope = null;
    _queue(() => _prune());
  }

  void open(String scope, void Function(List<Map<String, dynamic>>) ready) {
    _scope = scope;
    _queue(() async {
      final restored = <Map<String, dynamic>>[];
      final cutoff = DateTime.now()
          .subtract(const Duration(days: 7))
          .millisecondsSinceEpoch;
      try {
        await dir.create(recursive: true);
        await _prune(keep: scope);
        for (final suffix in ['previous', 'log']) {
          final f = File(p.join(dir.path, '$scope.$suffix'));
          if (!await f.exists()) continue;
          if (await f.length() > _limit * 2 ||
              (await f.lastModified()).millisecondsSinceEpoch < cutoff) {
            await f.delete();
            continue;
          }
          await for (final line
              in f
                  .openRead()
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())) {
            if (line.isEmpty) continue;
            try {
              final row = jsonDecode(line);
              if (row is! Map<String, dynamic>) continue;
              if (row['ack'] is String) {
                final until = restored.indexWhere((e) => e['id'] == row['ack']);
                if (until >= 0) restored.removeRange(0, until + 1);
                continue;
              }
              final valid = _restore(row, cutoff);
              if (valid != null) restored.add(valid);
              if (restored.length > Diagnostics._max) restored.removeAt(0);
            } catch (_) {
              // A torn final line is possible if the OS killed the app.
            }
          }
        }
      } catch (error) {
        // Never report a journal failure through the same journal.
        debugPrint('diagnostic.restore: ${Diagnostics.code(error)}');
      }
      ready(restored);
    });
  }

  void append(Map<String, dynamic> row) {
    _buffer.add(row);
    if (_buffer.length >= 40 || row['level'] != 'info') {
      persist();
    } else {
      _timer ??= Timer(const Duration(seconds: 1), persist);
    }
  }

  void persist({String? ack}) {
    _timer?.cancel();
    _timer = null;
    final scope = _scope;
    if (scope == null || (_buffer.isEmpty && ack == null)) return;
    final rows = [
      ..._buffer,
      if (ack != null) {'ack': ack},
    ];
    _buffer.clear();
    _queue(() async {
      final file = File(p.join(dir.path, '$scope.log'));
      final chunk = '\n${rows.map(jsonEncode).join('\n')}\n';
      if (await file.exists() && await file.length() + chunk.length > _limit) {
        await file.rename(p.join(dir.path, '$scope.previous'));
      }
      await file.writeAsString(chunk, mode: FileMode.append);
    });
  }
}
