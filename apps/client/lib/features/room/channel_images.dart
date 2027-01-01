part of 'attachment_view.dart';

/// Only used by messages returned by an authenticated history or send.
/// The disk copy lives across visits. Every widget gets its own image handle.
class ChannelImages {
  ChannelImages(this.client, this.channel, this.account);
  SpaceClient client;
  final String channel;
  final String? account;
  final _memory = <String, ui.Image>{};
  final _dimensions = <String, Size>{};
  Size? dimensions(SharedFile file) => _dimensions[_key(file)];
  final _pending = <String, Completer<void>>{};
  int _bytes = 0;
  bool _disposed = false;

  static DateTime? _lastTrim;
  static final _limit =
      (Platform.isAndroid || Platform.isIOS ? 32 : 80) * 1024 * 1024;
  static int _size(ui.Image image) => 4 * image.width * image.height;
  static String _key(SharedFile file) => sha256
      .convert(utf8.encode(jsonEncode([file.id, file.bytes, file.mime])))
      .toString();

  Future<File?> _path(String key) async {
    final user = account;
    if (user == null || user.isEmpty) return null;
    try {
      final scope = client.imageScope(user, channel);
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(scope)) return null;
      final root = await ChatCache.spaceRoot(
        ChatCache.owner(_service, user),
        client.id,
      );
      final dest = File(path.join(root.path, scope, '$key.png'));
      if (!await dest.exists()) {
        final previous = File(
          path.join(
            (await getApplicationSupportDirectory()).path,
            'channel-images-v1',
            scope,
            '$key.png',
          ),
        );
        if (await previous.exists()) {
          await dest.parent.create(recursive: true);
          await previous.rename(dest.path);
        }
      }
      return dest;
    } catch (_) {
      return null;
    }
  }

  String get _service => client.service;

  ui.Image? lookup(SharedFile file) {
    final k = _key(file);
    final hit = _memory.remove(k);
    if (hit == null) return null;
    _memory[k] = hit;
    return hit.clone();
  }

  void _keep(String key, ui.Image image) {
    _memory[key] = image;
    _dimensions[key] = Size(image.width.toDouble(), image.height.toDouble());
    _bytes += _size(image);
    while (_bytes > _limit) {
      final old = _memory.remove(_memory.keys.first)!;
      _bytes -= _size(old);
      old.dispose();
    }
  }

  Future<void> fetch(SharedFile file) {
    final k = _key(file);
    if (_disposed || _memory.containsKey(k)) return Future.value();
    final pending = _pending[k];
    if (pending != null) return pending.future;
    final done = _pending[k] = Completer<void>();
    final generation = ChatCache.generation;
    bool valid() => identical(_pending[k], done);
    _ImageQueue.add(() async {
      try {
        if (!valid() || _disposed) return;
        final dest = await _path(k);
        if (!valid() || _disposed) return;
        ui.Image? image;
        if (dest != null) {
          try {
            if (await dest.exists() && await dest.length() <= 4 * 1024 * 1024) {
              image = (await _firstFrame(await dest.readAsBytes(), 768)).image;
              try {
                await dest.setLastModified(DateTime.now());
              } catch (error) {
                Diagnostics.issue('cacheWrite', error);
              }
            }
          } catch (_) {
            /* A corrupt cache entry falls back to a fresh download. */
          }
        }
        if (image == null && valid() && !_disposed) {
          final data = file.preview
              ? await client.preview(channel, file)
              : await client.download(channel, file);
          if (!valid()) return;
          image = (await _firstFrame(data, 768)).image;
          if (valid() && dest != null && generation == ChatCache.generation) {
            unawaited(_save(dest, image.clone()));
          }
        }
        if (image != null) {
          if (valid() && !_disposed) {
            _keep(k, image);
          } else {
            image.dispose();
          }
        }
      } catch (_) {
        /* An unavailable image can be retried from its tile. */
      } finally {
        if (valid()) _pending.remove(k);
        done.complete();
      }
    });
    return done.future;
  }

  final _saving = <String, Object>{};
  Future<void> _save(File dest, ui.Image image) async {
    final key = path.basenameWithoutExtension(dest.path);
    final ticket = Object();
    final generation = ChatCache.generation;
    bool invalid() =>
        generation != ChatCache.generation || !identical(_saving[key], ticket);
    _saving[key] = ticket;
    final tmp = File(
      '${dest.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
      if (encoded == null || invalid()) return;
      await dest.parent.create(recursive: true);
      await tmp.writeAsBytes(
        encoded.buffer.asUint8List(
          encoded.offsetInBytes,
          encoded.lengthInBytes,
        ),
      );
      if (invalid()) return;
      await tmp.rename(dest.path);
      if (invalid()) {
        try {
          await dest.delete();
        } catch (error) {
          Diagnostics.issue('cacheCleanup', error);
        }
        return;
      }
      unawaited(_trim(dest.parent.parent.parent));
    } catch (_) {
      /* Caching must not block chat or overwrite a user's file. */
    } finally {
      image.dispose();
      if (identical(_saving[key], ticket)) _saving.remove(key);
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (error) {
        Diagnostics.issue('cacheCleanup', error);
      }
    }
  }

  static Future<void> _trim(Directory root) async {
    final now = DateTime.now();
    if (_lastTrim != null &&
        now.difference(_lastTrim!) < const Duration(minutes: 10)) {
      return;
    }
    _lastTrim = now;
    try {
      var total = 0;
      final files = <({File file, FileStat stat})>[];
      final folders = <Directory>[];
      await for (final item in root.list(recursive: true, followLinks: false)) {
        if (item is Directory) folders.add(item);
        if (item is File &&
            item.path.endsWith('.tmp') &&
            now.difference(await item.lastModified()) >
                const Duration(hours: 1)) {
          await item.delete();
        }
        if (item is! File ||
            !RegExp(
              r'^[0-9a-f]{64}\.png$',
            ).hasMatch(path.basename(item.path))) {
          continue;
        }
        final stat = await item.stat();
        total += stat.size;
        files.add((file: item, stat: stat));
      }
      files.sort((a, b) => a.stat.modified.compareTo(b.stat.modified));
      for (final entry in files) {
        if (total <=
            (Platform.isAndroid || Platform.isIOS ? 128 : 512) * 1024 * 1024) {
          break;
        }
        await entry.file.delete();
        total -= entry.stat.size;
      }
      for (final d in folders.reversed) {
        if (await d.exists() && await d.list().isEmpty) await d.delete();
      }
    } catch (error) {
      Diagnostics.issue('cacheCleanup', error);
    }
  }

  void revoke(SharedFile file) {
    final k = _key(file);
    _pending.remove(k);
    _dimensions.remove(k);
    _saving.remove(k);
    final image = _memory.remove(k);
    if (image != null) {
      _bytes -= _size(image);
      image.dispose();
    }
    unawaited(
      _path(k).then((item) async {
        try {
          await item?.delete();
        } catch (error) {
          Diagnostics.issue('cacheCleanup', error);
        }
      }),
    );
  }

  void dispose({bool denied = false}) {
    _disposed = true;
    for (final image in _memory.values) {
      image.dispose();
    }
    _memory.clear();
    _dimensions.clear();
    if (denied) {
      final user = account;
      if (user != null) {
        unawaited(
          ChatCache.clear(
            ChatCache.owner(_service, user),
            space: client.id,
            scope: client.imageScope(user, channel),
          ),
        );
      }
      _pending.clear();
      _saving.clear();
    }
  }
}
