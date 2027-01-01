import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class ChatCache {
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  static String owner(String server, String account) =>
      sha256.convert(utf8.encode(jsonEncode([server, account]))).toString();
  static Future<Directory> root(String owner) async {
    if (!_hash.hasMatch(owner)) throw const FormatException();
    return Directory(
      p.join(
        (await getApplicationCacheDirectory()).path,
        'channel-images-v2',
        owner,
      ),
    );
  }

  static String spaceKey(String space) =>
      sha256.convert(utf8.encode(space)).toString();
  static Future<Directory> spaceRoot(String owner, String space) async =>
      Directory(p.join((await root(owner)).path, spaceKey(space)));

  // Permission loss can race thumbnail encoders after the tile has scrolled
  // away. Invalidate outstanding disk writes as well as existing copies.
  static int _generation = 0;
  static int get generation => _generation;
  static Future<void> clear(
    String owner, {
    String? space,
    String? scope,
  }) async {
    _generation++;
    if (scope != null && !_hash.hasMatch(scope)) return;
    try {
      final base = space == null
          ? await root(owner)
          : await spaceRoot(owner, space);
      final dir = scope == null ? base : Directory(p.join(base.path, scope));
      if (!await dir.exists() || await FileSystemEntity.isLink(dir.path)) {
        return;
      }
      final dirs = <Directory>[];
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File &&
            RegExp(
              r'^[0-9a-f]{64}\.png(?:\.\d+\.tmp)?$',
            ).hasMatch(p.basename(e.path))) {
          await e.delete();
        }
        if (e is Directory) dirs.add(e);
      }
      for (final d in [...dirs.reversed, dir]) {
        if (await d.exists() && await d.list().isEmpty) await d.delete();
      }
    } on FileSystemException {
      return;
    } on UnsupportedError {
      return;
    } catch (_) {
      // Test and headless clients may not have a registered cache provider.
    }
  }
}
