import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import 'models.dart';
import 'room_controller.dart';

/// 兼容旧版 Windows 安装包的服务文件。发行版优先使用编译时的地址。
/// 文件损坏时不能静默切换至历史服务。
String? _portableService(String executable) {
  final file = File(p.join(p.dirname(executable), 'tuomeng-endpoint.txt'));
  try {
    if (!file.existsSync()) return null;
    if (file.lengthSync() > 2048) return '';
    final lines = file.readAsLinesSync();
    if (lines.length != 1) return '';
    final raw = lines.single.trim();
    if (RegExp(r'[\s\\]').hasMatch(raw)) return '';
    final url = InviteLinkParser.normalizeServerUrl(raw);
    return url != null && url.startsWith('https://') ? url : '';
  } on Exception {
    return '';
  }
}

/// The login endpoint belongs to an installation, not to a voice space.
/// A self-hosted build without an endpoint must wait for an invitation.
String resolveService(
  String stored, {
  required String platform,
  String packaged = const String.fromEnvironment('TUOMENG_DEFAULT_SERVER'),
}) {
  if (packaged.trim().isNotEmpty) {
    return InviteLinkParser.normalizeServerUrl(packaged) ?? '';
  }
  // A friend's computer is not a voice server. Only use an explicitly
  // configured address, including for local development on Windows.
  return InviteLinkParser.normalizeServerUrl(stored) ?? '';
}

class Space {
  Space.fromJson(Map<String, dynamic> data)
    : id = data['id'] as String,
      name = data['name'] as String,
      owner = data['role'] == 'owner',
      invite = data['inviteCode'] as String?,
      members = data['memberCount'] as int;
  final String id;
  final String name;
  final bool owner;
  final String? invite;
  final int members;
}

class LoginVault {
  const LoginVault();
  static const _storage = FlutterSecureStorage();
  Future<String?> read(String key) => _storage.read(key: key);
  Future<void> write(String key, String? value) => value == null
      ? _storage.delete(key: key)
      : _storage.write(key: key, value: value);
}

class LobbyController extends ChangeNotifier {
  LobbyController(
    this.room, {
    this.vault = const LoginVault(),
    this.browser,
    this.executable,
    this.packaged = const String.fromEnvironment('TUOMENG_DEFAULT_SERVER'),
  });
  final VoiceRoomController room;
  final LoginVault vault;
  final String packaged;
  final String? executable;
  String? _portable;
  final Future<bool> Function(Uri uri)? browser;

  String endpoint = '';
  String? inviteBaseUrl;
  bool acceptsHost(String? host) =>
      host == null || host == endpoint || host == inviteBaseUrl;

  String shareLink(Space space) {
    final address = inviteBaseUrl ?? endpoint;
    final host = Uri.parse(address).host;
    return Uri(
      scheme: 'tuomeng',
      host: 'join',
      queryParameters: {
        if (!{'127.0.0.1', 'localhost', '::1'}.contains(host))
          'server': address,
        'code': space.invite!,
      },
    ).toString();
  }

  String? error;
  String? warning;
  bool busy = false;
  bool ready = false;
  bool local = false;
  bool beta = false;
  bool requiresSecret = false;
  Set<String> providers = {};
  List<Space> spaces = [];
  String? pendingCode;
  String? savedName;
  String? _token;
  String? _poll;
  bool signedIn = false;
  bool _disposed = false;

  bool get waiting => _poll != null;
  bool get fixedService => packaged.trim().isNotEmpty || _portable != null;
  String get _key {
    final id = sha256.convert(
      utf8.encode('${room.bridge.profileId}\n$endpoint'),
    );
    return 'tuomeng.login.$id';
  }

  void _refresh() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _run(Future<void> Function() fn) async {
    if (busy || _disposed || room.isInRoom) return;
    busy = true;
    error = null;
    room.clearMessages();
    _refresh();
    try {
      await fn();
    } on ApiException catch (e) {
      if (e.statusCode == 401 && _token != null) await _forget();
      error = e.code == ApiErrorCode.networkError
          ? (!ready && !fixedService
                ? '上次选择的服务连接失败。请重试，或导入好友的完整邀请链接。'
                : '暂时连不上托梦，请检查网络后重试。')
          : e.displayMessage;
    } catch (_) {
      error = '连接没有完成，请重试或确认服务已更新。';
    } finally {
      busy = false;
      _refresh();
    }
  }

  Future<void> start() => _run(() async {
    final platform = room.bridge.platformName;
    if (platform == 'windows' && packaged.trim().isEmpty) {
      _portable = _portableService(executable ?? Platform.resolvedExecutable);
    }
    endpoint =
        _portable ??
        resolveService(
          room.settings.serverUrl,
          platform: platform,
          packaged: packaged,
        );
    await _loadLogin();
  });

  // A newly selected service is only persisted after a successful handshake.
  // Keep the target and invitation when retrying a temporary network failure.
  Future<void> retryConnection() =>
      fixedService || endpoint.isEmpty ? start() : _run(_loadLogin);

  Future<void> _loadLogin() async {
    ready = false;
    warning = null;
    inviteBaseUrl = null;
    providers = {};
    local = false;
    beta = false;
    _token = null;
    savedName = null;
    if (endpoint.isEmpty) {
      if (fixedService) error = '托梦连接配置有误，请联系服主更新安装包。';
      return;
    }
    try {
      final saved = await vault.read(_key);
      if (saved != null) {
        final record = jsonDecode(saved) as Map;
        savedName = record['nickname'] as String;
        _token = record['token'] as String;
      }
    } catch (_) {
      warning = '设备未能读取上次登录，请重新登录。';
    }
    final data = await room.api.lobby(endpoint, 'auth/options');
    if (data['service'] != 'tuomeng-server') {
      throw const FormatException('unexpected service');
    }
    providers = (data['providers'] as List).cast<String>().toSet();
    if (providers.isNotEmpty && Uri.parse(endpoint).scheme != 'https') {
      throw const ApiException(
        code: ApiErrorCode.invalidInput,
        message: '第三方登录需要加密连接，请联系服主。',
      );
    }
    local = data['local'] == true;
    beta = local && data['beta'] == true;
    inviteBaseUrl = InviteLinkParser.normalizeServerUrl(
      data['inviteBaseUrl'] as String?,
    );
    requiresSecret = data['createSecretRequired'] == true;
    ready = true;
    if (endpoint != room.settings.serverUrl) {
      await room.updateConnectionPrefs(serverUrl: endpoint);
    }
  }

  Future<void> selectService(String value, {String? code}) => _run(() async {
    final normalized = InviteLinkParser.normalizeServerUrl(value);
    if (normalized == null || signedIn || fixedService) {
      throw const ApiException(
        code: ApiErrorCode.invalidInput,
        message: '无法切换服务，请检查邀请链接。',
      );
    }
    endpoint = normalized;
    pendingCode = code;
    await _loadLogin();
  });

  void cancelLogin() {
    _poll = null;
    _refresh();
  }

  Future<void> authorize(String provider) => _run(() async {
    if (!providers.contains(provider)) return;
    final start = await room.api.lobby(
      endpoint,
      'auth/start',
      body: {'provider': provider},
    );
    final uri = Uri.parse(start['authorizationUrl'] as String);
    final expected = provider == 'qq'
        ? 'https://graph.qq.com/oauth2.0/authorize'
        : 'https://open.weixin.qq.com/connect/qrconnect';
    if (uri.userInfo.isNotEmpty ||
        '${uri.origin}${uri.path}' != expected ||
        !await (browser?.call(uri) ??
            launchUrl(uri, mode: LaunchMode.externalApplication))) {
      error = '无法打开官方授权页，请检查默认浏览器后重试。';
      return;
    }
    final ticket = start['pollToken'] as String;
    _poll = ticket;
    _refresh();
    final limit = DateTime.now().add(const Duration(minutes: 5));
    try {
      while (!_disposed && _poll == ticket && DateTime.now().isBefore(limit)) {
        final response = await room.api.lobby(
          endpoint,
          'auth/poll',
          body: {'pollToken': ticket},
        );
        if (_disposed || _poll != ticket) return;
        if (response['pending'] != true) {
          _poll = null;
          return _accept(response);
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (_poll == ticket) error = '授权已超时，请重新登录。';
    } finally {
      _poll = null;
    }
  });

  Future<void> tryLocal(String nickname, {String betaCode = ''}) =>
      _run(() async {
        if (!local) return;
        if (nickname.trim().isEmpty) {
          error = '请填写昵称。';
          return;
        }
        if (beta && betaCode.trim().isEmpty) {
          error = '请填写内测码。';
          return;
        }
        await _accept(
          await room.api.lobby(
            endpoint,
            'auth/local',
            body: {
              'nickname': nickname.trim(),
              if (beta) 'betaCode': betaCode.trim(),
            },
          ),
        );
      });

  Future<void> _accept(Map<String, dynamic> result) async {
    _token = result['token'] as String;
    await _saveName(result['user']['nickname'] as String);
    await _fetch();
  }

  Future<void> _saveName(String name) async {
    savedName = name;
    try {
      await vault.write(_key, jsonEncode({'nickname': name, 'token': _token}));
    } catch (_) {
      warning = '设备未能保存登录状态，关闭应用后需要重新登录。';
    }
    if (room.settings.nickname != name) {
      await room.updateConnectionPrefs(nickname: name);
    }
  }

  Future<void> _forget() async {
    signedIn = false;
    savedName = null;
    _token = null;
    spaces = [];
    try {
      await vault.write(_key, null);
    } catch (_) {
      warning = '设备未能清除上次的登录记录。';
    }
  }

  Future<void> logout() => _run(() async {
    try {
      await room.api.lobby(endpoint, 'auth/logout', token: _token, body: {});
    } finally {
      await _forget();
    }
  });

  Future<void> rename(String name) => _run(() async {
    final result = await room.api.lobby(
      endpoint,
      'auth/profile',
      token: _token,
      body: {'nickname': name},
    );
    await _saveName(result['user']['nickname'] as String);
  });

  Future<void> _fetch() async {
    final data = await room.api.lobby(endpoint, 'spaces', token: _token);
    final name = data['user']['nickname'] as String;
    if (savedName != name || room.settings.nickname != name) {
      await _saveName(name);
    }
    spaces = (data['spaces'] as List)
        .cast<Map<String, dynamic>>()
        .map(Space.fromJson)
        .toList();
    signedIn = true;
  }

  Future<void> refresh() => _run(_fetch);

  Future<void> _saveSpace(
    String path,
    Map<String, Object?> body, [
    String? secret,
  ]) async {
    final result = await room.api.lobby(
      endpoint,
      path,
      token: _token,
      body: body,
      createSecret: secret,
    );
    final space = Space.fromJson(result);
    spaces = [space, ...spaces.where((item) => item.id != space.id)];
  }

  Future<void> create(String name, String secret) =>
      _run(() => _saveSpace('spaces', {'name': name.trim()}, secret));

  Future<void> rotate(Space space) =>
      _run(() => _saveSpace('spaces/${space.id}/rotate', {}));

  Future<void> leave(Space space) => _run(() async {
    await room.api.lobby(
      endpoint,
      'spaces/${space.id}/leave',
      token: _token,
      body: {},
    );
    spaces = spaces.where((item) => item.id != space.id).toList();
  });

  Future<void> join(String raw) => _run(() async {
    final invite = InviteLinkParser.parse(raw);
    if (beta && invite?.inviteCode.toUpperCase().startsWith('TM-') == true) {
      error = '旧版 TM 邀请码已停用，请好友发一个 TS 开头的新邀请码。';
      return;
    }
    if (invite == null || !acceptsHost(invite.serverUrl)) {
      error = '邀请与当前服务不匹配，请确认发来的邀请。';
      return;
    }
    final code = invite.inviteCode.toUpperCase();
    if (code.startsWith('TM-')) {
      await room.joinRoom(
        serverUrl: endpoint,
        inviteCode: code,
        nickname: room.settings.nickname,
      );
    } else {
      await _saveSpace('spaces/join', {'inviteCode': code});
    }
    pendingCode = null;
  });

  Future<void> voice(Space space) => _run(() async {
    await room.enterSpaceVoice(() async {
      final result = await room.api.lobby(
        endpoint,
        'spaces/${space.id}/voice',
        token: _token,
        body: {},
      );
      return RoomSessionData.fromJson(result);
    }, inviteCode: space.invite);
  });

  @override
  void dispose() {
    _disposed = true;
    _poll = null;
    super.dispose();
  }
}
