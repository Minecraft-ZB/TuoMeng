import 'dart:convert';
import 'dart:typed_data';

import 'api_client.dart';

/// One cache per authenticated client. Never put the account credential in
/// a public image URL, disk cache, widget key or error report.
class PortraitBook {
  PortraitBook(this._api, this._server, this._token);
  final TuoMengApiClient _api;
  final String _server, _token;
  final _entries = <String, Future<Uint8List>>{};
  static const limit = 2 * 1024 * 1024;
  static const _capacity = 48;
  static String path([String? space, String? member]) {
    if (space == null) return 'auth/avatar';
    final root = 'spaces/${Uri.encodeComponent(space)}';
    if (member == null) return '$root/avatar';
    return '$root/members/${Uri.encodeComponent(member)}/avatar';
  }

  Portrait? get(String? version, {String? space, String? member}) {
    if (version == null || version.isEmpty) return null;
    final key = '${path(space, member)}?v=${Uri.encodeQueryComponent(version)}';
    return Portrait._(this, key);
  }

  Future<Uint8List> _read(String key) {
    final current = _entries.remove(key);
    if (current != null) return _entries[key] = current;
    if (_entries.length >= _capacity) _entries.remove(_entries.keys.first);
    late Future<Uint8List> result;
    result = _fetch(key).catchError((Object error) {
      if (identical(_entries[key], result)) _entries.remove(key);
      throw error;
    });
    return _entries[key] = result;
  }

  Future<Uint8List> _fetch(String key) async {
    final bytes = await _api.spaceFile(_server, key, _token);
    if (bytes.isEmpty || bytes.length > limit) {
      throw const FormatException('头像格式异常');
    }
    return bytes;
  }

  Future<String?> store(Uint8List? bytes, {String? space}) async {
    final target = path(space);
    final result = bytes == null
        ? await _api.lobby(_server, '$target/clear', token: _token, body: {})
        : jsonDecode(
                utf8.decode(
                  await _api.spaceFile(
                    _server,
                    target,
                    _token,
                    name: 'avatar',
                    bytes: bytes,
                  ),
                ),
              )
              as Map<String, dynamic>;
    final version = result['avatarVersion'] as String?;
    if (!result.containsKey('avatarVersion') ||
        (bytes == null
            ? version != null
            : version == null || version.isEmpty)) {
      throw const FormatException('未收到头像保存结果，请刷新后检查。');
    }
    _entries.removeWhere((key, _) => key.startsWith('$target?'));
    return version;
  }
}

class Portrait {
  const Portrait._(this._book, this._key);
  final PortraitBook _book;
  final String _key;
  Future<Uint8List> load() => _book._read(_key);
  @override
  int get hashCode => Object.hash(_book, _key);
  @override
  bool operator ==(Object other) =>
      other is Portrait && identical(other._book, _book) && other._key == _key;
}
