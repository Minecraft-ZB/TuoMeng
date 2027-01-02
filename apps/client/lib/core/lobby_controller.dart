import 'chat_cache.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import 'diagnostics.dart';
import 'echo_trace.dart';
import 'models.dart';
import 'portraits.dart';
import 'room_controller.dart';
import 'space_client.dart';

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
  String? confirmedEndpoint,
}) {
  if (confirmedEndpoint != null) {
    final chosen = InviteLinkParser.normalizeServerUrl(confirmedEndpoint);
    if (chosen != null && Uri.parse(chosen).scheme == 'https') return chosen;
  }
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
      avatarVersion = data['avatarVersion'] as String?,
      name = data['name'] as String,
      owner = data['role'] == 'owner',
      admin = data['role'] == 'admin',
      invite = (data['joinId'] ?? data['inviteCode']) as String?,
      locked = data['locked'] == true,
      totalMembers = (data['totalMembers'] ?? data['memberCount']) as int,
      members = data['memberCount'] as int;
  final String id;
  final String name;
  final String? avatarVersion;
  Space._updated(Space old, this.name, this.avatarVersion)
    : id = old.id,
      owner = old.owner,
      admin = old.admin,
      invite = old.invite,
      locked = old.locked,
      members = old.members,
      totalMembers = old.totalMembers;
  final bool owner;
  final bool admin;
  final String? invite;
  final int members, totalMembers;
  final bool locked;
}

class LoginVault {
  const LoginVault();
  static const _storage = FlutterSecureStorage();
  Future<String?> read(String key) => _storage.read(key: key);
  Future<void> write(String key, String? value) => value == null
      ? _storage.delete(key: key)
      : _storage.write(key: key, value: value);
}

/// Only successful, acknowledged visits count. Do not key this off the
/// nickname or the invitation, either of which can change or be reused.
class FirstVoiceVisit {
  FirstVoiceVisit(
    this.vault,
    String profile,
    String endpoint,
    String? actor,
    String space,
  ) : _key = actor == null || actor.isEmpty
          ? null
          : 'tuomeng.voiceVisit.${sha256.convert(utf8.encode(jsonEncode([profile, endpoint, actor, space])))}';

  final LoginVault vault;
  final String? _key;

  Future<bool> get needsMute async {
    try {
      final key = _key;
      return key == null || await vault.read(key) != 'seen';
    } catch (_) {
      return true;
    }
  }

  Future<void> acknowledge() async {
    try {
      final key = _key;
      if (key != null) await vault.write(key, 'seen');
    } catch (_) {
      // Keep the next visit safely muted if local storage is unavailable.
    }
  }
}

String _accountSuffix(String id) =>
    id.length > 8 ? id.substring(id.length - 8) : id;

/// Only display information crosses the confirmation dialog boundary.
class LoginPreview {
  const LoginPreview(
    this.nickname,
    this.suffix,
    this.spaceCount,
    this.firstSpace,
  );
  final String nickname, suffix;
  final int spaceCount;
  final String? firstSpace;
}

class _Login {
  const _Login(this.nickname, this.token, this.deviceKey, this.id);
  _Login.fromJson(Map record)
    : nickname = record['nickname'] as String,
      token = record['token'] as String,
      deviceKey = record['deviceKey'] as String?,
      id = record['userId'] as String?;

  final String nickname, token;
  final String? deviceKey, id;
  String get label =>
      id == null ? nickname : '$nickname · ${_accountSuffix(id!)}';

  Map<String, String> toJson() => {
    'nickname': nickname,
    'token': token,
    'deviceKey': ?deviceKey,
    'userId': ?id,
  };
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
  EchoTracePump? _trace;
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
  bool deviceLogin = false;
  String? _deviceKey;
  String? _userId;
  List<_Login> _previous = [];
  String? get accountSuffix =>
      _userId == null ? null : _accountSuffix(_userId!);
  List<String> get savedAccounts => _previous.map((a) => a.label).toList();
  int _revision = 0;
  bool _refreshing = false;
  bool confirmingLogin = false;
  bool beta = false;
  bool requiresSecret = false;
  Set<String> providers = {};
  List<Space> spaces = [];
  String? pendingCode;
  String? savedName;
  String? _token;
  PortraitBook? _book;
  String? _avatarVersion;
  PortraitBook get _photos =>
      _book ??= PortraitBook(room.api, endpoint, _token!);
  Portrait? get portrait => _token == null ? null : _photos.get(_avatarVersion);
  Portrait? serverPortrait(Space s) =>
      _token == null ? null : _photos.get(s.avatarVersion, space: s.id);
  SpaceClient? activeSpace;
  FirstVoiceVisit? _firstVoice;
  bool get firstVoiceMuted => _firstVoice != null;
  void acknowledgeFirstVoice() {
    if (!room.isSpaceCall ||
        room.connectionPhase != RoomConnectionPhase.connected) {
      return;
    }
    final pending = _firstVoice;
    room.confirmFirstVoice();
    _firstVoice = null;
    if (pending != null) unawaited(pending.acknowledge());
    _refresh();
  }

  String activeChannel = 'default';
  // Speaking indicators and RTT redraw the sidebar many times per minute.
  // Keep one client until its account or destination changes, so in-flight
  // image downloads and previews survive those unrelated updates.
  SpaceClient? _view;
  SpaceClient access(Space s) {
    final current = _view;
    if (_token != null &&
        current != null &&
        current.id == s.id &&
        current.name == s.name) {
      return current;
    }
    return _view = SpaceClient(room.api, endpoint, _token!, s.id, s.name);
  }

  String? _poll;
  bool signedIn = false;
  void _bindDiagnostics({bool? monitor}) {
    final d = Diagnostics.instance;
    final account = _userId, token = _token, server = endpoint;
    if (d == null || _disposed || !signedIn || account == null || token == null) {
      return;
    }
    d.bind(
      server,
      account,
      (body) => room.api.uploadDiagnostics(server, token, body),
      monitor: monitor ?? d.monitor,
      monitorLink: () => room.api.monitorLink(server, token),
    );
    if (Platform.isWindows && d.monitor && !usingCustomService &&
        server == InviteLinkParser.normalizeServerUrl(packaged) &&
        Uri.tryParse(server)?.isScheme('https') == true) {
      _trace ??= EchoTracePump(
        room,
        () {
          if (_disposed || !d.monitor || !signedIn || endpoint != server ||
              _userId != account || !room.isSpaceCall ||
              !room.isCapturingAudio ||
              room.connectionPhase != RoomConnectionPhase.connected) {
            return null;
          }
          return room.session?.participantId;
        },
        (body) {
          if (_disposed || !d.monitor || _userId != account ||
              endpoint != server || _token == null) {
            throw StateError('inactive');
          }
          return room.api.echoDiagnostic(server, _token!, body);
        },
        () => room.members.length,
      );
    } else {
      _trace?.dispose();
      _trace = null;
    }
  }

  bool _disposed = false;

  bool get waiting => _poll != null;
  // Invitations must never replace the built-in endpoint by themselves.
  bool get fixedService => packaged.trim().isNotEmpty || _portable != null;
  String? get defaultService =>
      _portable ?? InviteLinkParser.normalizeServerUrl(packaged);
  String get _overrideKey =>
      'tuomeng.service.${sha256.convert(utf8.encode('${room.bridge.profileId}\n$defaultService'))}';
  bool get usingCustomService =>
      endpoint.isNotEmpty && endpoint != defaultService;
  String get _key {
    final id = sha256.convert(
      utf8.encode('${room.bridge.profileId}\n$endpoint'),
    );
    return 'tuomeng.login.$id';
  }

  void _refresh() {
    if (!_disposed) notifyListeners();
  }

  // Only allow server-list operations during a call. Login and voice changes stay exclusive.
  Future<void> _run(Future<void> Function() fn, {bool listOnly = false}) async {
    if (busy || _disposed || (room.isInRoom && !listOnly)) return;
    _revision++;
    busy = true;
    error = null;
    room.clearMessages();
    _refresh();
    try {
      await fn();
    } on ApiException catch (e) {
      error = e.code == ApiErrorCode.networkError
          ? (!ready && !fixedService
                ? '上次选择的服务连接失败。请重试，或导入好友的完整邀请链接。'
                : '暂时连不上托梦，请检查网络后重试。')
          : e.displayMessage;
    } catch (e) {
      Diagnostics.event('app.error', {
        'category': 'lobby',
        'code': Diagnostics.code(e),
      }, level: 'error');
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
    String? explicit;
    if (fixedService) {
      try {
        explicit = await vault.read(_overrideKey);
      } on Exception catch (e) {
        Diagnostics.event('account.session', {
          'phase': 'failed',
          'code': Diagnostics.code(e),
        }, level: 'warn');
      }
    }
    endpoint = resolveService(
      room.settings.serverUrl,
      platform: platform,
      packaged: _portable ?? packaged,
      confirmedEndpoint: explicit,
    );
    if (_portable == '' && explicit == null) endpoint = '';
    await _loadLogin();
  });

  // A newly selected service is only persisted after a successful handshake.
  // Keep the target and invitation when retrying a temporary network failure.
  Future<void> retryConnection() =>
      endpoint.isEmpty ? start() : _run(_loadLogin);

  Future<void> _loadLogin() async {
    _trace?.dispose();
    _trace = null;
    Diagnostics.instance?.unbind();
    Diagnostics.event('account.session', {
      'phase': 'start',
      'endpoint': fixedService ? 'default' : 'custom',
    });
    ready = false;
    warning = null;
    inviteBaseUrl = null;
    providers = {};
    local = false;
    deviceLogin = false;
    _deviceKey = null;
    _userId = null;
    _previous = [];
    signedIn = false;
    spaces = [];
    activeSpace = null;
    activeChannel = 'default';
    beta = false;
    _view = null;
    _token = null;
    _book = null;
    _avatarVersion = null;
    savedName = null;
    if (endpoint.isEmpty) {
      if (fixedService) error = '托梦连接配置有误，请联系服主更新安装包。';
      return;
    }
    try {
      final saved = await vault.read(_key);
      if (saved != null) {
        final record = jsonDecode(saved) as Map;
        final login = _Login.fromJson(record);
        _previous = (record['previous'] as List? ?? const [])
            .cast<Map>()
            .map(_Login.fromJson)
            .toList();
        _use(login);
      }
    } catch (e) {
      Diagnostics.event('account.session', {
        'phase': 'failed',
        'code': Diagnostics.code(e),
      }, level: 'warn');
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
    final uri = Uri.parse(endpoint);
    deviceLogin =
        local &&
        data['deviceLogin'] == true &&
        (uri.scheme == 'https' ||
            {'127.0.0.1', 'localhost', '::1'}.contains(uri.host));
    beta = local && data['beta'] == true;
    inviteBaseUrl = InviteLinkParser.normalizeServerUrl(
      data['inviteBaseUrl'] as String?,
    );
    requiresSecret = data['createSecretRequired'] == true;
    ready = true;
    if (endpoint != room.settings.serverUrl) {
      await room.updateConnectionPrefs(serverUrl: endpoint);
    }
    if (_token != null) await _rememberLocal();
  }

  Future<void> selectService(
    String value, {
    String? code,
    bool confirmed = false,
  }) => _run(() async {
    final normalized = InviteLinkParser.normalizeServerUrl(value);
    if (normalized == null ||
        signedIn ||
        (fixedService && !confirmed) ||
        (confirmed &&
            normalized != defaultService &&
            Uri.parse(normalized).scheme != 'https')) {
      throw const ApiException(
        code: ApiErrorCode.invalidInput,
        message: '无法切换服务，请检查邀请链接。',
      );
    }
    endpoint = normalized;
    pendingCode = code;
    await _loadLogin();
    if (confirmed && fixedService && ready) {
      try {
        await vault.write(_overrideKey, usingCustomService ? endpoint : null);
      } on Exception catch (e) {
        warning = '未能记住服务地址，下次启动请核对当前服务。';
        Diagnostics.event('account.session', {
          'phase': 'failed',
          'code': Diagnostics.code(e),
        }, level: 'warn');
      }
    }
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
        if (!local || _token != null) return;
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
    _view = null;
    _token = result['token'] as String;
    _book = null;
    _avatarVersion = result['user']['avatarVersion'] as String?;
    await _saveName(result['user']['nickname'] as String);
    await _rememberLocal();
    await _fetch();
  }

  Future<void> _rememberLocal() async {
    if (!deviceLogin || _deviceKey != null || _token == null) return;
    try {
      final result = await room.api.lobby(
        endpoint,
        'auth/device',
        token: _token,
        body: {},
      );
      _deviceKey = result['deviceKey'] as String;
      await _saveName(savedName!);
    } on ApiException catch (e) {
      if (e.statusCode == 400) {
        deviceLogin = false;
        return;
      }
      if (e.statusCode == 401) {
        await _forget();
        throw const ApiException(
          code: ApiErrorCode.unauthorized,
          message: '旧登录已失效。如有恢复码，请选择找回原账号。同名会创建新账号。',
        );
      }
      // Retain the valid access session if enrollment is temporarily unavailable.
      warning = '本机暂时无法自动续期，请稍后重新打开托梦。';
    }
  }

  // Only account requests can invalidate a login. A denied invite or
  // an incorrect creation secret must not clear a saved device.
  Future<Map<String, dynamic>> _accountRequest(
    String path, {
    Map<String, Object?>? body,
  }) async {
    Future<Map<String, dynamic>> request() =>
        room.api.lobby(endpoint, path, token: _token, body: body);
    try {
      return await request();
    } on ApiException catch (e) {
      if (e.statusCode != 401) rethrow;
      if (_deviceKey == null) {
        await _forget();
        rethrow;
      }
      if (!deviceLogin) rethrow;
    }
    try {
      final next = await room.api.lobby(
        endpoint,
        'auth/renew',
        token: _deviceKey,
        body: {},
      );
      _checkIdentity(_userId, next['user']['id'] as String);
      _view = null;
      _token = next['token'] as String;
      _bindDiagnostics();
      _book = null;
      await _saveName(next['user']['nickname'] as String);
    } on ApiException catch (e) {
      if (e.statusCode == 401) await _forget();
      rethrow;
    }
    return request();
  }

  Future<({List<Map<String, dynamic>> devices, DateTime? recoveredAt})>
  devices({String? remove}) async {
    final result = await _accountRequest(
      'auth/sessions',
      body: remove == null ? null : {'remove': remove},
    );
    final used = result['recoveredAt'] as int?;
    return (
      devices: (result['devices'] as List).cast<Map<String, dynamic>>(),
      recoveredAt: used == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(used),
    );
  }

  Future<String?> rotateRecovery() async {
    String? code;
    await _run(() async {
      if (!deviceLogin || !signedIn) return;
      final result = await _accountRequest('auth/recovery', body: {});
      code = result['recoveryCode'] as String;
    });
    return code;
  }

  _Login? get _current =>
      _token == null ? null : _Login(savedName!, _token!, _deviceKey, _userId);

  void _use(_Login? login) {
    _book = null;
    _avatarVersion = null;
    savedName = login?.nickname;
    _view = null;
    _token = login?.token;
    _deviceKey = login?.deviceKey;
    _userId = login?.id;
  }

  // One secure write commits both sides. Do not split a session from the
  // device key that renews it, even if the application closes mid-switch.
  Future<void> _persist(_Login? login, List<_Login> previous) => vault.write(
    _key,
    login == null
        ? null
        : jsonEncode({
            ...login.toJson(),
            if (previous.isNotEmpty)
              'previous': previous.map((a) => a.toJson()).toList(),
          }),
  );

  void _checkIdentity(String? expected, String actual) {
    if (actual.isEmpty || (expected != null && expected != actual)) {
      throw const FormatException('account mismatch');
    }
  }

  List<Space> _readSpaces(Map<String, dynamic> data) => (data['spaces'] as List)
      .cast<Map<String, dynamic>>()
      .map(Space.fromJson)
      .toList();

  Future<void> _discard(_Login login) async {
    if (login.token == _token ||
        login.deviceKey != null && login.deviceKey == _deviceKey) {
      return;
    }
    try {
      await room.api.lobby(
        endpoint,
        'auth/logout',
        token: login.deviceKey ?? login.token,
        body: {},
      );
    } catch (_) {
      // This unused temporary session never entered the local vault.
    }
  }

  Future<void> recover(
    String code, {
    Future<bool> Function(LoginPreview)? confirm,
  }) => _run(() async {
    if (!deviceLogin) return;
    final result = await room.api.lobby(
      endpoint,
      'auth/recover',
      body: {'recoveryCode': code.trim()},
    );
    final login = _Login(
      result['user']['nickname'] as String,
      result['token'] as String,
      null,
      result['user']['id'] as String,
    );
    try {
      await _activate(login, confirm: confirm);
    } finally {
      // The server also revokes a device by its matching session token.
      if (login.token != _token) await _discard(login);
    }
  });

  Future<void> switchBack(int index) => _run(() async {
    if (!deviceLogin || index < 0 || index >= _previous.length) return;
    final saved = _previous[index];
    try {
      await _activate(saved, saved: saved);
    } on ApiException catch (e) {
      if (e.statusCode != 401 || saved.deviceKey == null) rethrow;
      final next = await room.api.lobby(
        endpoint,
        'auth/renew',
        token: saved.deviceKey,
        body: {},
      );
      _checkIdentity(saved.id, next['user']['id'] as String);
      await _activate(
        _Login(
          next['user']['nickname'] as String,
          next['token'] as String,
          saved.deviceKey,
          next['user']['id'] as String,
        ),
        saved: saved,
      );
    }
  });

  Future<void> _activate(
    _Login candidate, {
    _Login? saved,
    Future<bool> Function(LoginPreview)? confirm,
  }) async {
    final current = _current;
    final data = await room.api.lobby(
      endpoint,
      'spaces',
      token: candidate.token,
    );
    final id = data['user']['id'] as String;
    _checkIdentity(candidate.id, id);
    final name = data['user']['nickname'] as String;
    final list = _readSpaces(data);
    if (current != null && confirm != null) {
      confirmingLogin = true;
      _refresh();
      try {
        final accepted = await confirm(
          LoginPreview(
            name,
            _accountSuffix(id),
            list.length,
            list.firstOrNull?.name,
          ),
        );
        if (!accepted) return;
      } finally {
        confirmingLogin = false;
        _refresh();
      }
    }
    if (_disposed || room.isInRoom) return;
    final device =
        candidate.deviceKey ??
        (await room.api.lobby(
              endpoint,
              'auth/device',
              token: candidate.token,
              body: {},
            ))['deviceKey']
            as String;
    if (device.isEmpty || (current?.id != id && current?.deviceKey == device)) {
      throw const FormatException('invalid device');
    }
    final next = _Login(name, candidate.token, device, id);
    final previous = <_Login>[
      if (current != null && current.id != id) current,
      for (final other in _previous)
        if (other != saved && other.id != id) other,
    ];
    final replaced = [
      if (current != null && current.id == id) current,
      for (final old in _previous)
        if (old != saved && old.id == id) old,
    ];
    try {
      await _persist(next, previous);
    } catch (_) {
      error = '无法安全保存登录，已保留原账号。请检查设备存储后重试。';
      return;
    }
    _use(next);
    _avatarVersion = data['user']['avatarVersion'] as String?;
    _previous = previous;
    activeSpace = null;
    activeChannel = 'default';
    if (current != null) pendingCode = null;
    _reconcileSpaces(list);
    signedIn = true;
    _bindDiagnostics(monitor: data['monitor'] == true);
    warning = null;
    for (final old in replaced) {
      await _discard(old);
    }
    if (room.settings.nickname != name) {
      await room.updateConnectionPrefs(nickname: name);
    }
  }

  Future<void> _saveName(String name) async {
    savedName = name;
    try {
      await _persist(_current, _previous);
    } catch (_) {
      warning = '设备未能保存登录状态，关闭应用后需要重新登录。';
    }
    if (room.settings.nickname != name) {
      await room.updateConnectionPrefs(nickname: name);
    }
  }

  Future<void> _forget() async {
    if (_userId != null) {
      unawaited(ChatCache.clear(ChatCache.owner(endpoint, _userId!)));
    }
    _trace?.dispose();
    _trace = null;
    Diagnostics.instance?.unbind();
    activeSpace = null;
    activeChannel = 'default';
    pendingCode = null;
    signedIn = false;
    _use(_previous.isEmpty ? null : _previous.removeAt(0));
    spaces = [];
    try {
      await _persist(_current, _previous);
    } catch (_) {
      warning = '设备未能清除上次的登录记录。';
    }
  }

  Future<void> logout() => _run(() async {
    // A device key remains revocable even if its short session has expired.
    try {
      await room.api.lobby(
        endpoint,
        'auth/logout',
        token: deviceLogin ? _deviceKey ?? _token : _token,
        body: {},
      );
    } on ApiException catch (e) {
      if (e.statusCode != 401 || _deviceKey != null) rethrow;
    }
    await _forget();
  });

  Future<void> rename(String name) => _run(() async {
    final body = {'nickname': name};
    final result = room.isInRoom
        ? await room.api.lobby(
            endpoint,
            'auth/profile',
            token: _token,
            body: body,
          )
        : await _accountRequest('auth/profile', body: body);
    await _saveName(result['user']['nickname'] as String);
  }, listOnly: true);

  void _replaceSpace(String id, String name, String? version) {
    spaces = [
      for (final item in spaces)
        if (item.id == id) Space._updated(item, name, version) else item,
    ];
  }

  Future<void> renameSpace(Space space, String name) => _run(() async {
    final detail = await access(space).rename(name);
    _replaceSpace(space.id, detail.name, detail.avatarVersion);
  }, listOnly: true);

  Future<void> changePortrait(Uint8List? image, {Space? space}) =>
      _run(() async {
        final version = await _photos.store(image, space: space?.id);
        if (space == null) {
          _avatarVersion = version;
        } else {
          final current = spaces.where((s) => s.id == space.id).firstOrNull;
          if (current != null) _replaceSpace(space.id, current.name, version);
        }
      }, listOnly: true);

  // Adopt changes made on the other device using the existing room poll.
  // No login/voice replacement and no extra requests on speaking updates.
  Future<void> observeProfile(Space space, SpaceDetail detail) async {
    if (_disposed || busy || !signedIn || detail.self != _userId) return;
    final me = detail.me;
    final current = spaces.where((s) => s.id == space.id).firstOrNull;
    if (current == null || me == null) return;
    var changed = false;
    if (detail.name.isNotEmpty &&
        (current.name != detail.name ||
            current.avatarVersion != detail.avatarVersion)) {
      _replaceSpace(space.id, detail.name, detail.avatarVersion);
      changed = true;
    }
    if (_avatarVersion != me.avatarVersion || savedName != me.name) {
      _avatarVersion = me.avatarVersion;
      if (savedName != me.name) await _saveName(me.name);
      changed = true;
    }
    if (changed) _refresh();
  }

  void _reconcileSpaces(List<Space> list) {
    final user = _userId;
    if (user != null) {
      final current = list.map((s) => s.id).toSet();
      for (final old in spaces) {
        if (!current.contains(old.id)) {
          unawaited(
            ChatCache.clear(ChatCache.owner(endpoint, user), space: old.id),
          );
        }
      }
    }
    spaces = list;
  }

  Future<void> _fetch() async {
    final data = await _accountRequest('spaces');
    final name = data['user']['nickname'] as String;
    final id = data['user']['id'] as String;
    _checkIdentity(_userId, id);
    final list = _readSpaces(data);
    _avatarVersion = data['user']['avatarVersion'] as String?;
    if (_userId != id || savedName != name || room.settings.nickname != name) {
      _userId = id;
      await _saveName(name);
    }
    spaces = list;
    signedIn = true;
    _bindDiagnostics(monitor: data['monitor'] == true);
  }

  Future<void> refresh() => _run(_fetch);

  /// A server can be deleted while listening to another one. Refresh only
  /// membership here, never replace the active login from a background read.
  Future<void> refreshMemberships() async {
    if (!room.isInRoom) return refresh();
    await _run(() async {
      final data = await room.api.lobby(endpoint, 'spaces', token: _token);
      _checkIdentity(_userId, data['user']['id'] as String);
      _reconcileSpaces(_readSpaces(data));
      _bindDiagnostics(monitor: data['monitor'] == true);
      _avatarVersion = data['user']['avatarVersion'] as String?;
    }, listOnly: true);
  }

  Object get accountScope => (endpoint, _userId, room.bridge.profileId);

  Future<void> refreshOnResume() async {
    if (_refreshing || !signedIn || busy || _disposed || room.isInRoom) return;
    final revision = _revision;
    _refreshing = true;
    try {
      final data = await room.api.lobby(endpoint, 'spaces', token: _token);
      if (_disposed || _revision != revision || room.isInRoom) return;
      _checkIdentity(_userId, data['user']['id'] as String);
      _reconcileSpaces(_readSpaces(data));
      _bindDiagnostics(monitor: data['monitor'] == true);
      _avatarVersion = data['user']['avatarVersion'] as String?;
      final name = data['user']['nickname'] as String?;
      if (name != null && savedName != name) await _saveName(name);
      _refresh();
    } on ApiException catch (e) {
      if (e.statusCode == 401 && _revision == revision && _deviceKey != null) {
        await refresh();
      }
    } catch (_) {
      // Keep the known-good list if the resumed network is not ready.
    } finally {
      _refreshing = false;
    }
  }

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

  Future<void> create(String name, String secret, {String password = ''}) =>
      _run(
        () => _saveSpace('spaces', {
          'name': name.trim(),
          if (password.isNotEmpty) 'password': password,
        }, secret),
        listOnly: true,
      );

  Future<void> rotate(Space space) =>
      _run(() => _saveSpace('spaces/${space.id}/rotate', {}), listOnly: true);

  Future<void> leave(Space space) => _run(() async {
    await room.api.lobby(
      endpoint,
      'spaces/${space.id}/leave',
      token: _token,
      body: {},
    );
    _reconcileSpaces(spaces.where((item) => item.id != space.id).toList());
  });

  Future<void> join(String raw, {String password = ''}) => _run(() async {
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
      if (room.isInRoom) {
        error = '请先离开当前语音，再加入临时房间。';
        return;
      }
      await room.joinRoom(
        serverUrl: endpoint,
        inviteCode: code,
        nickname: room.settings.nickname,
      );
    } else {
      await _saveSpace('spaces/join', {
        'inviteCode': code,
        if (password.isNotEmpty) 'password': password,
      });
    }
    pendingCode = null;
  }, listOnly: true);

  Future<void> voice(
    Space space, {
    String channel = 'default',
    bool muted = false,
    bool deafened = false,
    String? expectedParticipantId,
  }) => _run(() async {
    final client = access(space);
    final visit = FirstVoiceVisit(
      vault,
      room.bridge.profileId,
      endpoint,
      _userId,
      space.id,
    );
    final first = !space.owner && await visit.needsMute;
    if (_disposed || !signedIn || room.isInRoom) return;
    _firstVoice = first ? visit : null;
    activeSpace = client;
    activeChannel = channel;
    final clock = Stopwatch()..start();
    final d = Diagnostics.instance;
    if (d != null) {
      d.call++;
      d.route = 'unknown';
    }
    Diagnostics.event('voice.join', {
      'phase': 'start',
      'muted': first || muted,
      'deafened': deafened,
    });
    try {
      await room.enterSpaceVoice(
        () =>
            client.admit(channel, expectedParticipantId: expectedParticipantId),
        inviteCode: space.invite,
        firstVisit: first,
        startMuted: muted,
        startDeafened: deafened,
      );
      Diagnostics.event('voice.join', {
        'phase': room.isInRoom ? 'success' : 'cancelled',
        'durationMs': clock.elapsedMilliseconds,
        'muted': room.isManualMuted,
      });
    } on ApiException catch (e) {
      Diagnostics.event('voice.join', {
        'phase': 'failed',
        'code': Diagnostics.code(e),
        'durationMs': clock.elapsedMilliseconds,
      }, level: 'error');
      rethrow;
    } catch (e) {
      Diagnostics.event('voice.join', {
        'phase': 'failed',
        'code': Diagnostics.code(e),
        'durationMs': clock.elapsedMilliseconds,
      }, level: 'error');
      // Never pass raw SDK exceptions or room credentials into the lobby.
      error = '没能连上语音频道，请再点一次「加入语音」。小队和聊天记录会保留。';
    } finally {
      if (!room.isInRoom && identical(activeSpace, client)) {
        _firstVoice = null;
        activeSpace = null;
        activeChannel = 'default';
      }
    }
  });

  bool _switching = false;
  Future<void> switchChannel(String channel, {bool moved = false}) async {
    if (_switching ||
        busy ||
        !room.isSpaceCall ||
        room.isBusy ||
        channel == activeChannel) {
      return;
    }
    final space = spaces.where((s) => s.id == activeSpace?.id).firstOrNull;
    if (space == null) return;
    _switching = true;
    final muted = room.isManualMuted || moved || room.isHostMuted;
    final deafened = room.isDeafened;
    final previous = moved ? room.session : null;
    final server = endpoint;
    try {
      final generation = room.callGeneration;
      // The server must still see the old participant to authorize an
      // admin move atomically. A stale device may never initiate a fresh join.
      if (moved && previous == null) return;
      await room.leaveRoom(keepForMove: moved);
      if (_disposed ||
          !signedIn ||
          room.voiceReplaced ||
          room.callGeneration != generation + 1) {
        return;
      }
      await voice(
        space,
        channel: channel,
        muted: muted,
        deafened: deafened,
        expectedParticipantId: previous?.participantId,
      );
    } finally {
      _switching = false;
      if (previous != null && !room.isInRoom) {
        try {
          await room.api.leaveRoom(
            serverUrl: server,
            roomId: previous.roomId,
            sessionToken: previous.sessionToken,
          );
        } catch (_) {
          // Already retired by a move or another device.
        }
      }
    }
  }

  @override
  void dispose() {
    _trace?.dispose();
    _trace = null;
    Diagnostics.instance?.unbind();
    _disposed = true;
    _poll = null;
    super.dispose();
  }
}
