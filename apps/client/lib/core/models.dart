import 'dart:convert';
import 'dart:io' show Platform;

/// Share only the device category for this voice admission.
String? get localVoiceDevice => switch (Platform.operatingSystem) {
  'android' || 'ios' => 'mobile',
  'windows' || 'macos' || 'linux' => 'desktop',
  _ => null,
};

String? voiceDeviceKind(Object? value) =>
    value == 'mobile' || value == 'desktop' ? value as String : null;

/// 语音输入模式：自由麦（VAD）或按键说话（PTT）。
enum VoiceInputMode {
  vad,
  ptt,
}

/// Opus microphone encoding limits. On-wire traffic also includes overhead.
enum VoiceQuality {
  economy('省流', 24),
  standard('标准', 48),
  high('高清', 96),
  enhanced('高清+', 128),
  ultra('超清', 192),
  maximum('最高', 320);

  const VoiceQuality(this.label, this.kbps);
  final String label;
  final int kbps;
  int get bitsPerSecond => kbps * 1000;
}

/// 协议固定错误码（与 `docs/protocol-v1.md` 第 3.7 节一致）。
enum ApiErrorCode {
  invalidInput('INVALID_INPUT'),
  unauthorized('UNAUTHORIZED'),
  createSecretRequired('CREATE_SECRET_REQUIRED'),
  forbiddenHostOnly('FORBIDDEN_HOST_ONLY'),
  roomLocked('ROOM_LOCKED'),
  participantKicked('PARTICIPANT_KICKED'),
  voiceReplaced('VOICE_REPLACED'),
  roomNotFound('ROOM_NOT_FOUND'),
  inviteInvalidOrRevoked('INVITE_INVALID_OR_REVOKED'),
  roomFull('ROOM_FULL'),
  rateLimited('RATE_LIMITED'),
  livekitUnavailable('LIVEKIT_UNAVAILABLE'),
  internalError('INTERNAL_ERROR'),
  networkError('NETWORK_ERROR'),
  unknown('UNKNOWN');

  const ApiErrorCode(this.wireCode);

  final String wireCode;

  static ApiErrorCode fromWire(String? raw) {
    if (raw == null || raw.isEmpty) {
      return ApiErrorCode.unknown;
    }
    for (final value in ApiErrorCode.values) {
      if (value.wireCode == raw) {
        return value;
      }
    }
    return ApiErrorCode.unknown;
  }

  /// 面向玩家的中文大白话错误提示。
  String get friendlyMessage {
    return switch (this) {
      ApiErrorCode.invalidInput => '填写信息有误，请检查昵称、房间号或服务器地址',
      ApiErrorCode.unauthorized => '当前通话凭证已失效，请重新进房',
      ApiErrorCode.createSecretRequired => '该服务器开启了建房口令保护，请填写建房口令',
      ApiErrorCode.forbiddenHostOnly => '只有房主才能执行这项管理操作',
      ApiErrorCode.roomLocked => '房间已被房主锁定，暂时无法加入新成员',
      ApiErrorCode.participantKicked => '你已被房主移出该房间，无法再次加入',
      ApiErrorCode.voiceReplaced => '你的账号已在另一台设备加入语音，此设备已退出通话。',
      ApiErrorCode.roomNotFound => '房间不存在或已关闭',
      ApiErrorCode.inviteInvalidOrRevoked => '邀请码无效或已被房主撤销',
      ApiErrorCode.roomFull => '房间人数已满，请稍后再试或新建房间',
      ApiErrorCode.rateLimited => '操作过于频繁，请稍等片刻再试',
      ApiErrorCode.livekitUnavailable => '语音媒体服务暂时不可用，请稍后重试',
      ApiErrorCode.internalError => '服务器内部开小差了，请稍后重试',
      ApiErrorCode.networkError => '无法连接到服务器，请检查网络和服务器地址',
      ApiErrorCode.unknown => '请求失败，请稍后重试',
    };
  }
}

/// 统一 API 异常。
class ApiException implements Exception {
  const ApiException({
    required this.code,
    required this.message,
    this.statusCode,
    this.retryable = false,
  });

  final ApiErrorCode code;
  final String message;
  final int? statusCode;
  final bool retryable;

  String get displayMessage =>
      message.trim().isNotEmpty ? message.trim() : code.friendlyMessage;

  @override
  String toString() =>
      'ApiException(code=${code.wireCode}, status=$statusCode, retryable=$retryable, message=$message)';
}

/// 邀请链接解析结果。
class InviteLinkPayload {
  const InviteLinkPayload({
    this.serverUrl,
    required this.inviteCode,
  });

  final String? serverUrl;
  final String inviteCode;
}

/// 三端统一传输安全门禁（Shift Left 防错）：
///
/// 仅允许 `localhost`、`127.0.0.1`、`::1`、`.local` 及 RFC 1918 局域网私网段
/// （`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`）使用明文 `http://` / `ws://` 进行本机或同 Wi-Fi 联调；
/// 所有公网域名与公网 IP 强制要求 `https://` / `wss://` 加密连接。
abstract final class TransportSecurityPolicy {
  static const String publicHttpRejectedMessage =
      '公网服务器地址必须使用 https:// 加密连接（仅 localhost、127.0.0.1、::1、.local 及局域网私网段 10.x / 172.16-31.x / 192.168.x 允许 http:// 联调）';

  static const String publicWsRejectedMessage =
      '公网语音媒体地址必须使用 wss:// 加密连接（仅 localhost、127.0.0.1、::1、.local 及局域网私网段 10.x / 172.16-31.x / 192.168.x 允许 ws:// 联调）';

  static final RegExp _ipv4SegmentPattern = RegExp(r'^(0|[1-9][0-9]{0,2})$');

  /// 判断目标主机名/IP 是否属于允许明文联调的回环、`.local` 或 RFC 1918 私网主机。
  static bool isCleartextAllowedHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    if (host.isEmpty) {
      return false;
    }
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (host == 'localhost' || host == '::1' || host == '0:0:0:0:0:0:0:1') {
      return true;
    }
    if (host.endsWith('.local') &&
        host.length > '.local'.length &&
        !host.startsWith('.')) {
      return true;
    }

    final octets = _tryParseStrictIpv4(host);
    if (octets == null) {
      return false;
    }
    final o1 = octets[0];
    final o2 = octets[1];

    // 127.0.0.1（以及 RFC 1122 127.0.0.0/8 回环段）
    if (o1 == 127) {
      return true;
    }
    // RFC 1918: 10.0.0.0/8
    if (o1 == 10) {
      return true;
    }
    // RFC 1918: 172.16.0.0/12 (172.16.0.0 - 172.31.255.255)
    if (o1 == 172 && o2 >= 16 && o2 <= 31) {
      return true;
    }
    // RFC 1918: 192.168.0.0/16
    if (o1 == 192 && o2 == 168) {
      return true;
    }
    return false;
  }

  static List<int>? _tryParseStrictIpv4(String host) {
    final parts = host.split('.');
    if (parts.length != 4) {
      return null;
    }
    final values = <int>[];
    for (final part in parts) {
      if (!_ipv4SegmentPattern.hasMatch(part)) {
        return null;
      }
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) {
        return null;
      }
      values.add(n);
    }
    return values;
  }

  /// 校验 HTTP/HTTPS 地址（供 API 请求、服务器配置与更新下载共用）。
  static ({Uri? uri, String? error}) validateHttpUri(String? rawUrl) {
    final trimmed = (rawUrl ?? '').trim();
    if (trimmed.isEmpty) {
      return (uri: null, error: '请填写服务器地址（http:// 或 https://）');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return (
        uri: null,
        error: '服务器地址格式无效，请填写如 http://127.0.0.1:8780 或 https://voice.example.com',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return (uri: null, error: '服务器地址仅支持 http:// 或 https:// 协议');
    }
    if (scheme == 'http' && !isCleartextAllowedHost(uri.host)) {
      return (uri: null, error: publicHttpRejectedMessage);
    }
    return (uri: uri, error: null);
  }

  /// 校验 LiveKit WebSocket 地址（公网强制 `wss://`，本机/局域网允许 `ws://`）。
  static ({Uri? uri, String? error}) validateWebSocketUri(String? rawUrl) {
    final trimmed = (rawUrl ?? '').trim();
    if (trimmed.isEmpty) {
      return (uri: null, error: '缺少语音媒体连接地址');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return (uri: null, error: '语音媒体地址格式无效');
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'ws' && scheme != 'wss') {
      return (uri: null, error: '语音媒体地址仅支持 ws:// 或 wss:// 协议');
    }
    if (scheme == 'ws' && !isCleartextAllowedHost(uri.host)) {
      return (uri: null, error: publicWsRejectedMessage);
    }
    return (uri: uri, error: null);
  }
}

/// 邀请链接与服务器地址规范化解析器（严格遵循 `docs/protocol-v1.md` 第 2 节）。
abstract final class InviteLinkParser {
  static final RegExp _inviteCodePattern =
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{3,31}$');

  /// 校验并规范化服务器基础地址（包含三端统一公网 HTTPS 门禁，返回明确中文提示）。
  static ({String? url, String? error}) validateServerUrl(String? raw) {
    final checked = TransportSecurityPolicy.validateHttpUri(raw);
    if (checked.uri == null) {
      return (url: null, error: checked.error);
    }
    final uri = checked.uri!;
    if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      return (url: null, error: '请提供不含账号和查询参数的服务入口');
    }
    final normalizedPath = uri.path.replaceAll(RegExp(r'/+$'), '');
    final rebuilt = Uri(
      scheme: uri.scheme.toLowerCase(),
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: normalizedPath,
    );
    return (url: rebuilt.toString(), error: null);
  }

  /// 规范化服务器基础地址（仅允许合法且通过 [TransportSecurityPolicy] 的 http / https 地址）。
  static String? normalizeServerUrl(String? raw) {
    return validateServerUrl(raw).url;
  }

  /// 解析以下格式：
  /// 1. `tuomeng://join?server=<urlEncodedBaseUrl>&code=<inviteCode>`
  /// 2. `https://<host>/#join?server=<urlEncodedBaseUrl>&code=<inviteCode>`
  /// 3. `https://<host>/join?server=<urlEncodedBaseUrl>&code=<inviteCode>`
  /// 4. 纯邀请码（如 `TM-XXXX-XXXX`）
  static InviteLinkPayload? parse(String rawInput) {
    try {
      return _parse(rawInput);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static InviteLinkPayload? _parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    // 处理纯邀请码输入（无 scheme）
    if (!trimmed.contains('://') && _inviteCodePattern.hasMatch(trimmed)) {
      return InviteLinkPayload(inviteCode: trimmed.toUpperCase());
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return null;
    }

    Map<String, String> params = <String, String>{};
    if (uri.scheme.toLowerCase() == 'tuomeng') {
      if (uri.host.toLowerCase() != 'join' &&
          !uri.path.toLowerCase().endsWith('/join')) {
        return null;
      }
      params = uri.queryParameters;
    } else if (uri.scheme.toLowerCase() == 'http' ||
        uri.scheme.toLowerCase() == 'https') {
      if (uri.fragment.isNotEmpty) {
        final frag = uri.fragment;
        final queryIndex = frag.indexOf('?');
        if (queryIndex != -1) {
          final prefix = frag.substring(0, queryIndex).toLowerCase();
          if (prefix == 'join' || prefix == '/join') {
            params = Uri.splitQueryString(frag.substring(queryIndex + 1));
          }
        }
      }
      if (params.isEmpty &&
          (uri.path.toLowerCase() == '/join' ||
              uri.path.toLowerCase().endsWith('/join'))) {
        params = uri.queryParameters;
      }
    } else {
      return null;
    }

    final code = (params['code'] ?? '').trim();
    if (!_inviteCodePattern.hasMatch(code)) {
      return null;
    }

    final rawServer = params['server'];
    String? normalizedServer;
    if (rawServer != null && rawServer.trim().isNotEmpty) {
      normalizedServer = normalizeServerUrl(rawServer);
      if (normalizedServer == null) return null;
    } else if (uri.scheme.toLowerCase() == 'http' ||
        uri.scheme.toLowerCase() == 'https') {
      normalizedServer = normalizeServerUrl(
        Uri(
          scheme: uri.scheme,
          host: uri.host,
          port: uri.hasPort ? uri.port : null,
        ).toString(),
      );
    }

    if (uri.scheme != 'tuomeng' && normalizedServer == null) return null;
    return InviteLinkPayload(
      serverUrl: normalizedServer,
      inviteCode: code,
    );
  }
}

/// 服务端健康状态（`GET /healthz`）。
class ServerHealth {
  const ServerHealth({
    required this.ok,
    required this.service,
    required this.version,
    required this.livekitReady,
    required this.devMode,
  });

  final bool ok;
  final String service;
  final String version;
  final bool livekitReady;
  final bool devMode;

  factory ServerHealth.fromJson(Map<String, dynamic> json) {
    return ServerHealth(
      ok: json['ok'] == true,
      service: (json['service'] ?? 'tuomeng-server').toString(),
      version: (json['version'] ?? 'unknown').toString(),
      livekitReady: json['livekitReady'] == true,
      devMode: json['devMode'] == true,
    );
  }
}

/// 建房/进房/续期返回的当前房间会话信息。
class RoomSessionData {
  const RoomSessionData({
    required this.roomId,
    required this.roomName,
    required this.participantId,
    required this.nickname,
    required this.role,
    required this.isLocked,
    required this.isHostMuted,
    required this.sessionToken,
    required this.sessionExpiresAt,
    required this.livekitUrl,
    required this.livekitToken,
    this.inviteCode,
    this.inviteLink,
    this.serverVersion,
  });

  final String roomId;
  final String roomName;
  final String? inviteCode;
  final String? inviteLink;
  final String participantId;
  final String nickname;
  final String role;
  final bool isLocked;
  final bool isHostMuted;
  final String sessionToken;
  final DateTime sessionExpiresAt;
  final String livekitUrl;
  final String livekitToken;
  final String? serverVersion;

  bool get isHost => role == 'host';

  RoomSessionData copyWith({
    String? roomName,
    String? inviteCode,
    bool clearInviteCode = false,
    String? inviteLink,
    bool clearInviteLink = false,
    String? role,
    bool? isLocked,
    bool? isHostMuted,
    String? sessionToken,
    DateTime? sessionExpiresAt,
    String? livekitUrl,
    String? livekitToken,
  }) {
    return RoomSessionData(
      roomId: roomId,
      roomName: roomName ?? this.roomName,
      inviteCode: clearInviteCode ? null : (inviteCode ?? this.inviteCode),
      inviteLink: clearInviteLink ? null : (inviteLink ?? this.inviteLink),
      participantId: participantId,
      nickname: nickname,
      role: role ?? this.role,
      isLocked: isLocked ?? this.isLocked,
      isHostMuted: isHostMuted ?? this.isHostMuted,
      sessionToken: sessionToken ?? this.sessionToken,
      sessionExpiresAt: sessionExpiresAt ?? this.sessionExpiresAt,
      livekitUrl: livekitUrl ?? this.livekitUrl,
      livekitToken: livekitToken ?? this.livekitToken,
      serverVersion: serverVersion,
    );
  }

  factory RoomSessionData.fromJson(
    Map<String, dynamic> json, {
    String? fallbackNickname,
  }) {
    final expiresRaw = (json['sessionExpiresAt'] ?? '').toString();
    final expiresAt = DateTime.tryParse(expiresRaw) ??
        DateTime.now().toUtc().add(const Duration(minutes: 15));
    return RoomSessionData(
      roomId: (json['roomId'] ?? '').toString(),
      roomName: (json['roomName'] ?? '托梦小队').toString(),
      inviteCode: json['inviteCode']?.toString(),
      inviteLink: json['inviteLink']?.toString(),
      participantId: (json['participantId'] ?? '').toString(),
      nickname: (json['nickname'] ?? fallbackNickname ?? '玩家').toString(),
      role: (json['role'] ?? 'member').toString(),
      isLocked: json['isLocked'] == true,
      isHostMuted: json['isHostMuted'] == true,
      sessionToken: (json['sessionToken'] ?? '').toString(),
      sessionExpiresAt: expiresAt,
      livekitUrl: (json['livekitUrl'] ?? '').toString(),
      livekitToken: (json['livekitToken'] ?? '').toString(),
      serverVersion: json['serverVersion']?.toString(),
    );
  }
}

/// 服务端成员快照条目。
class ServerRoomMember {
  const ServerRoomMember({
    this.actorId,
    required this.participantId,
    required this.nickname,
    required this.role,
    required this.isHostMuted,
    this.joinedAt,
    this.deviceKind,
  });

  final String? actorId;
  final String participantId;
  final String nickname;
  final String role;
  final bool isHostMuted;
  final DateTime? joinedAt;
  final String? deviceKind;

  bool get isHost => role == 'host';

  factory ServerRoomMember.fromJson(Map<String, dynamic> json) {
    final joinedRaw = json['joinedAt']?.toString();
    return ServerRoomMember(
      actorId: json['actorId'] as String?,
      participantId: (json['participantId'] ?? '').toString(),
      nickname: (json['nickname'] ?? '玩家').toString(),
      role: (json['role'] ?? 'member').toString(),
      isHostMuted: json['isHostMuted'] == true,
      joinedAt: joinedRaw != null ? DateTime.tryParse(joinedRaw) : null,
      deviceKind: voiceDeviceKind(json['deviceKind']),
    );
  }
}

/// 服务端房间状态快照（`GET /api/v1/rooms/:roomId/state`）。
class RoomServerSnapshot {
  const RoomServerSnapshot({
    this.voiceConnected,
    required this.roomId,
    required this.roomName,
    required this.isLocked,
    required this.inviteActive,
    this.inviteCode,
    required this.members,
  });

  final String roomId;
  final String roomName;
  final bool isLocked;
  final bool inviteActive;
  final String? inviteCode;
  final List<ServerRoomMember> members;
  /// Null when the media server didn't confirm either state.
  final bool? voiceConnected;

  factory RoomServerSnapshot.fromJson(Map<String, dynamic> json) {
    final rawMembers = json['members'];
    final members = rawMembers is List
        ? rawMembers
            .whereType<Map<String, dynamic>>()
            .map(ServerRoomMember.fromJson)
            .toList(growable: false)
        : const <ServerRoomMember>[];
    return RoomServerSnapshot(
      voiceConnected: json['voiceConnected'] is bool ? json['voiceConnected'] as bool : null,
      roomId: (json['roomId'] ?? '').toString(),
      roomName: (json['roomName'] ?? '托梦小队').toString(),
      isLocked: json['isLocked'] == true,
      inviteActive: json['inviteActive'] != false,
      inviteCode: json['inviteCode']?.toString(),
      members: members,
    );
  }
}

/// 客户端 UI 展示用的合并成员视图模型（整合服务端角色/硬禁麦 + LiveKit 说话/连接状态 + 本地单人音量）。
class RoomMemberView {
  static const double maxListeningVolume = 2.0;

  static double listeningVolume(double value) =>
      value.isFinite ? value.clamp(0.0, maxListeningVolume) : 1.0;

  const RoomMemberView({
    required this.participantId,
    required this.nickname,
    required this.role,
    required this.isLocal,
    required this.isSpeaking,
    required this.isMuted,
    required this.isHostMuted,
    required this.isDeafened,
    required this.inputMode,
    required this.volume,
    this.isLiveKitConnected = true,
    this.deviceKind,
    this.rttMs,
  });

  final String participantId;
  final String nickname;
  final String role;
  final bool isLocal;
  final bool isSpeaking;
  final bool isMuted;
  final bool isHostMuted;
  final bool isDeafened;
  final VoiceInputMode inputMode;

  /// 本机收听该成员的倍率，0 静音，1 原音量，最高 2 倍。
  final double volume;
  final bool isLiveKitConnected;
  final String? deviceKind;

  /// 该成员到语音服务器的网络往返时间。未测到或已过期时为空。
  final double? rttMs;

  bool get isHost => role == 'host';

  RoomMemberView copyWith({
    String? nickname,
    String? role,
    bool? isSpeaking,
    bool? isMuted,
    bool? isHostMuted,
    bool? isDeafened,
    VoiceInputMode? inputMode,
    double? volume,
    bool? isLiveKitConnected,
  }) {
    return RoomMemberView(
      participantId: participantId,
      nickname: nickname ?? this.nickname,
      role: role ?? this.role,
      isLocal: isLocal,
      isSpeaking: isSpeaking ?? this.isSpeaking,
      isMuted: isMuted ?? this.isMuted,
      isHostMuted: isHostMuted ?? this.isHostMuted,
      isDeafened: isDeafened ?? this.isDeafened,
      inputMode: inputMode ?? this.inputMode,
      volume: listeningVolume(volume ?? this.volume),
      isLiveKitConnected: isLiveKitConnected ?? this.isLiveKitConnected,
      deviceKind: deviceKind,
      rttMs: rttMs,
    );
  }
}

/// 临时房间文字消息（DataChannel Topic: `tuomeng.chat`；仅存内存最多 100 条，绝不落盘）。
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.text,
    required this.sentAtMs,
    required this.isLocal,
  });

  static const String topic = 'tuomeng.chat';
  static const int maxLength = 500;
  static const int maxMemoryMessages = 100;

  final String id;
  final String senderId;
  final String senderName;
  final String text;
  final int sentAtMs;
  final bool isLocal;

  DateTime get sentAt => DateTime.fromMillisecondsSinceEpoch(sentAtMs);

  Map<String, Object?> toWireJson() => {
        'type': 'chat',
        'id': id,
        'senderId': senderId,
        'senderName': senderName,
        'text': text,
        'sentAt': sentAtMs,
      };

  List<int> encodeBytes() => utf8.encode(jsonEncode(toWireJson()));

  static ChatMessage? tryDecodeBytes(
    List<int> bytes, {
    required String localParticipantId,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      if (decoded['type'] != 'chat') {
        return null;
      }
      final text = (decoded['text'] ?? '').toString().trim();
      if (text.isEmpty) {
        return null;
      }
      final senderId = (decoded['senderId'] ?? '').toString();
      final sentAtRaw = decoded['sentAt'];
      final sentAtMs = sentAtRaw is int
          ? sentAtRaw
          : DateTime.now().millisecondsSinceEpoch;
      return ChatMessage(
        id: (decoded['id'] ?? '$senderId-$sentAtMs').toString(),
        senderId: senderId,
        senderName: (decoded['senderName'] ?? '成员').toString(),
        text: text.length > maxLength ? text.substring(0, maxLength) : text,
        sentAtMs: sentAtMs,
        isLocal: senderId == localParticipantId,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 成员实时语音状态同步载荷（DataChannel Topic: `tuomeng.state`）。
class MemberStateSyncPayload {
  const MemberStateSyncPayload({
    required this.senderId,
    required this.muted,
    required this.deafened,
    required this.inputMode,
    this.micChangedByUser = false,
  });

  static const String topic = 'tuomeng.state';

  // Initial state, device changes, PTT and reconnects are all silent.
  final bool micChangedByUser;

  final String senderId;
  final bool muted;
  final bool deafened;
  final VoiceInputMode inputMode;

  List<int> encodeBytes() => utf8.encode(
        jsonEncode({
          'type': 'state',
          if (micChangedByUser) 'micChangedByUser': true,
          'senderId': senderId,
          'muted': muted,
          'deafened': deafened,
          'inputMode': inputMode.name,
        }),
      );

  static MemberStateSyncPayload? tryDecodeBytes(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      if (decoded['type'] != 'state') {
        return null;
      }
      final senderId = (decoded['senderId'] ?? '').toString();
      if (senderId.isEmpty) {
        return null;
      }
      final modeRaw = (decoded['inputMode'] ?? 'vad').toString();
      return MemberStateSyncPayload(
        senderId: senderId,
        micChangedByUser: decoded['micChangedByUser'] == true &&
            decoded['muted'] is bool && decoded['deafened'] == false &&
            decoded['inputMode'] == 'vad',
        muted: decoded['muted'] == true,
        deafened: decoded['deafened'] == true,
        inputMode: modeRaw == 'ptt' ? VoiceInputMode.ptt : VoiceInputMode.vad,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Windows 本机外放处理。实际检测到的设备类型不覆盖用户的选择。
enum PlaybackMode { auto, headphones, speaker, bluetooth }

/// 音频前处理开关（默认全开，支持在设置页独立开关）。
class AudioProcessingSettings {
  const AudioProcessingSettings({
    this.echoCancellation = true,
    this.noiseSuppression = true,
    this.autoGainControl = true,
  });

  final bool echoCancellation;
  final bool noiseSuppression;
  final bool autoGainControl;

  AudioProcessingSettings copyWith({
    bool? echoCancellation,
    bool? noiseSuppression,
    bool? autoGainControl,
  }) {
    return AudioProcessingSettings(
      echoCancellation: echoCancellation ?? this.echoCancellation,
      noiseSuppression: noiseSuppression ?? this.noiseSuppression,
      autoGainControl: autoGainControl ?? this.autoGainControl,
    );
  }

  Map<String, Object?> toJson() => {
        'echoCancellation': echoCancellation,
        'noiseSuppression': noiseSuppression,
        'autoGainControl': autoGainControl,
      };

  factory AudioProcessingSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) {
      return const AudioProcessingSettings();
    }
    return AudioProcessingSettings(
      echoCancellation: json['echoCancellation'] != false,
      noiseSuppression: json['noiseSuppression'] != false,
      autoGainControl: json['autoGainControl'] != false,
    );
  }
}

/// WebRTC 网络链路指标快照（明确区分：仅网络延迟与丢包，不等同嘴到耳声学总延迟）。
class NetworkMetricsSnapshot {
  const NetworkMetricsSnapshot({
    this.rttMs,
    this.sendKbps,
    this.packetLossPercent,
    this.jitterMs,
    this.updatedAt,
  });

  final double? rttMs;
  final double? sendKbps;
  final double? packetLossPercent;
  final double? jitterMs;
  final DateTime? updatedAt;

  bool get hasSamples =>
      rttMs != null || packetLossPercent != null || sendKbps != null;

  NetworkMetricsSnapshot copyWith({
    double? rttMs,
    double? sendKbps,
    double? packetLossPercent,
    double? jitterMs,
    DateTime? updatedAt,
  }) {
    return NetworkMetricsSnapshot(
      rttMs: rttMs ?? this.rttMs,
      sendKbps: sendKbps ?? this.sendKbps,
      packetLossPercent: packetLossPercent ?? this.packetLossPercent,
      jitterMs: jitterMs ?? this.jitterMs,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// 房间连接状态。
enum RoomConnectionPhase {
  idle,
  connecting,
  connected,
  reconnecting,
  disconnected,
}

/// 自托管更新清单中的单平台条目（`docs/protocol-v1.md` 第 4 节）。
class UpdatePlatformArtifact {
  const UpdatePlatformArtifact({
    required this.platformKey,
    required this.version,
    required this.buildNumber,
    this.minSupportedBuild = 1,
    this.mandatory = false,
    this.notes = '',
    this.url,
    this.sha256,
    this.sizeBytes,
    this.fileSignatureEd25519,
    this.installerType,
    this.applicationId,
    this.signingCertSha256,
    this.distribution,
    this.testflightUrl,
  });

  final String platformKey;
  final String version;
  final int buildNumber;
  final int minSupportedBuild;
  final bool mandatory;
  final String notes;
  final String? url;
  final String? sha256;
  final int? sizeBytes;
  final String? fileSignatureEd25519;
  final String? installerType;
  final String? applicationId;
  final String? signingCertSha256;
  final String? distribution;
  final String? testflightUrl;

  factory UpdatePlatformArtifact.fromJson(
    String platformKey,
    Map<String, dynamic> json,
  ) {
    return UpdatePlatformArtifact(
      platformKey: platformKey,
      version: (json['version'] ?? '').toString(),
      buildNumber: (json['buildNumber'] as num?)?.toInt() ?? 0,
      minSupportedBuild: (json['minSupportedBuild'] as num?)?.toInt() ?? 1,
      mandatory: json['mandatory'] == true,
      notes: (json['notes'] ?? '').toString(),
      url: json['url']?.toString(),
      sha256: json['sha256']?.toString(),
      sizeBytes: (json['sizeBytes'] as num?)?.toInt(),
      fileSignatureEd25519: json['fileSignatureEd25519']?.toString(),
      installerType: json['installerType']?.toString(),
      applicationId: json['applicationId']?.toString(),
      signingCertSha256: json['signingCertSha256']?.toString(),
      distribution: json['distribution']?.toString(),
      testflightUrl: json['testflightUrl']?.toString(),
    );
  }
}

/// 自托管更新清单。
class UpdateManifest {
  const UpdateManifest({
    required this.schemaVersion,
    required this.channel,
    required this.generatedAt,
    required this.platforms,
  });

  final int schemaVersion;
  final String channel;
  final DateTime? generatedAt;
  final Map<String, UpdatePlatformArtifact> platforms;

  UpdatePlatformArtifact? platformFor(String key) => platforms[key];

  factory UpdateManifest.fromJson(Map<String, dynamic> json) {
    final platformsRaw = json['platforms'];
    final map = <String, UpdatePlatformArtifact>{};
    if (platformsRaw is Map<String, dynamic>) {
      for (final entry in platformsRaw.entries) {
        if (entry.value is Map<String, dynamic>) {
          map[entry.key] = UpdatePlatformArtifact.fromJson(
            entry.key,
            entry.value as Map<String, dynamic>,
          );
        }
      }
    }
    return UpdateManifest(
      schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 1,
      channel: (json['channel'] ?? 'stable').toString(),
      generatedAt: DateTime.tryParse((json['generatedAt'] ?? '').toString()),
      platforms: map,
    );
  }
}
