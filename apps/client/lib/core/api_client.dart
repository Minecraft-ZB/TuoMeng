import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:uuid/uuid.dart';

import 'package:http/http.dart' as http;

import 'direct_network.dart';
import 'diagnostics.dart';
import 'models.dart';

part 'chat_transfer.dart';

/// 托梦房间、邀请、短期凭证与房主管控 HTTP API 客户端（严格对齐 `docs/protocol-v1.md` 第 3 节）。
class TuoMengApiClient {
  TuoMengApiClient({
    http.Client? httpClient,
    Duration timeout = const Duration(seconds: 12),
  })  : _http = httpClient ?? (Platform.isAndroid && directNetwork.supported
            ? AndroidServiceClient(directNetwork)
            : http.Client()),
        _ownsClient = httpClient == null,
        _timeout = timeout;

  final http.Client _http;
  final bool _ownsClient;
  final Duration _timeout;

  void close() {
    if (_ownsClient) {
      _http.close();
    }
  }

  /// Only lobby requests carry the device login, never a voice-room token.
  Future<Map<String, dynamic>> lobby(
    String serverUrl,
    String path, {
    String? token,
    String? createSecret,
    Map<String, Object?>? body,
  }) {
    return _requestJson(
      body == null ? 'GET' : 'POST',
      _buildUri(serverUrl, '/api/v1/$path'),
      headers: {
        if (token != null) 'Authorization': 'Bearer $token',
        if (createSecret != null && createSecret.trim().isNotEmpty)
          'X-Create-Secret': createSecret.trim(),
      },
      body: body,
    );
  }

  static const avatarLimit = 10 * 1024 * 1024;

  // Deliberately separate from _requestJson. Recording these requests would
  // create an endless stream of diagnostics about the uploader itself.
  Future<Map<String,dynamic>> _monitorPost(
    String server, String token, String path, Map<String,Object?> body,
  ) async {
    final target = _buildUri(server, '/api/v1/$path');
    if (!target.isScheme('https') || target.userInfo.isNotEmpty) {
      throw const FormatException();
    }
    final request = http.Request('POST', target)
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['Content-Type'] = 'application/json'
      ..bodyBytes = utf8.encode(jsonEncode(body));
    const timeout = Duration(seconds: 7);
    final response = await _http.send(request).timeout(timeout);
    final data = BytesBuilder(copy:false);
    await for (final chunk in response.stream.timeout(timeout)) {
      if (data.length + chunk.length > 4096) throw const FormatException();
      data.add(chunk);
    }
    if (response.statusCode != 200) throw const HttpException('diagnostics');
    return jsonDecode(utf8.decode(data.takeBytes())) as Map<String,dynamic>;
  }

  Future<Map<String,dynamic>> uploadDiagnostics(
    String server, String token, Map<String,Object?> body,
  ) => _monitorPost(server, token, 'diagnostics', body);

  Future<Map<String,dynamic>> echoDiagnostic(
    String server, String token, Map<String,Object?> body,
  ) => _monitorPost(server, token, 'monitor/echo/write', body);

  Future<Uri> monitorLink(String server, String token) async {
    final reply = await _monitorPost(server, token, 'monitor/code', const {});
    final code = reply['code'];
    if (code is! String || !RegExp(r'^[a-zA-Z0-9_-]{32}$').hasMatch(code)) {
      throw const FormatException();
    }
    return _buildUri(server, '/api/v1/monitor').replace(fragment:'code=$code');
  }

  Future<Uint8List> spaceFile(String server, String path, String token, {
    String? name,
    Uint8List? bytes,
  }) async {
    final uri = _buildUri(server, '/api/v1/$path');
    final request = http.Request(bytes == null ? 'GET' : 'POST', uri)
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token';
    if (bytes != null) {
      if (bytes.isEmpty || bytes.length > avatarLimit || name == null) {
        throw const FormatException('请选择 10 MB 以内的非空文件');
      }
      request.headers['X-File-Name'] = Uri.encodeComponent(name);
      request.headers['Content-Type'] = 'application/octet-stream';
      request.bodyBytes = bytes;
    }
    const timeout = Duration(seconds: 60);
    final response = await _http.send(request).timeout(timeout);
    final output = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(timeout)) {
      if (output.length + chunk.length > avatarLimit) {
        throw const FormatException('文件超过 10 MB');
      }
      output.add(chunk);
    }
    final data = output.takeBytes();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      Map<String,dynamic> error = {};
      try {
        error = jsonDecode(utf8.decode(data)) as Map<String,dynamic>;
      } catch (_) {
        // A non-JSON response still has an authoritative HTTP status.
        error = const {};
      }
      throw parseErrorResponse(response.statusCode, error);
    }
    return data;
  }

  Future<Uint8List> thumbnail(String server,String path,String token) async {
    final req=http.Request('GET',_buildUri(server,'/api/v1/$path'))
      ..followRedirects=false
      ..headers['Authorization']='Bearer $token';
    final response=await _http.send(req).timeout(_timeout);
    final data=BytesBuilder(copy:false);
    await for(final bytes in response.stream.timeout(_timeout)){
      if(data.length+bytes.length>4*1024*1024)throw const FormatException('缩略图大小异常');
      data.add(bytes);
    }
    if(response.statusCode!=200||response.headers['content-type']!='image/webp')throw const FormatException('缩略图加载失败');
    return data.takeBytes();
  }

  Uri spaceEventsUri(String server,String path) => _buildUri(server,'/api/v1/$path/events');

  Uri _buildUri(String serverUrl, String path) {
    final checked = InviteLinkParser.validateServerUrl(serverUrl);
    if (checked.url == null) {
      throw ApiException(
        code: ApiErrorCode.invalidInput,
        message: checked.error ?? '服务器地址格式无效，请填写以 http:// 或 https:// 开头的地址',
      );
    }
    final uri = Uri.parse('${checked.url}$path');
    final transportChecked = TransportSecurityPolicy.validateHttpUri(
      uri.toString(),
    );
    if (transportChecked.uri == null) {
      throw ApiException(
        code: ApiErrorCode.invalidInput,
        message: transportChecked.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
    }
    return transportChecked.uri!;
  }

  Future<Map<String, dynamic>> _requestJson(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    Map<String, Object?>? body,
  }) async {
    final clock = Stopwatch()..start();
    final trace = Diagnostics.trace();
    void report({Object? error, int? status}) {
      if (trace == null) return;
      Diagnostics.event('api.request', {
        'trace':trace,
        'operation':Diagnostics.operation(uri),
        'method':method,
        'status':?status,
        'durationMs':clock.elapsedMilliseconds,
        if (error != null) 'code':Diagnostics.code(error),
      },level:error == null ? 'info' : 'warn');
    }
    final mergedHeaders = <String, String>{
      'X-TM-Trace': ?trace,
      if (uri.path.endsWith('/voice') ||
          uri.path.endsWith('/rooms') ||
          uri.path.endsWith('/rooms/join'))
        ...{'X-TM-Share': '1', 'X-TM-Share-Version': '2'},
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json; charset=utf-8',
      ...?headers,
    };

    http.Response response;
    try {
      final encoded = body == null ? null : jsonEncode(body);
      switch (method) {
        case 'GET':
          response = await _http.get(uri, headers: mergedHeaders).timeout(_timeout);
        case 'POST':
          response = await _http
              .post(uri, headers: mergedHeaders, body: encoded)
              .timeout(_timeout);
        default:
          throw UnsupportedError('Unsupported HTTP method: $method');
      }
    } on TimeoutException catch (e) {
      report(error:e);
      throw const ApiException(
        code: ApiErrorCode.networkError,
        message: '连接服务器超时，请检查网络或服务器状态',
        retryable: true,
      );
    } on SocketException catch (e) {
      report(error:e);
      throw const ApiException(
        code: ApiErrorCode.networkError,
        message: '无法连接服务器，请检查地址是否正确以及服务是否已启动',
        retryable: true,
      );
    } on http.ClientException catch (e) {
      report(error:e);
      throw ApiException(
        code: ApiErrorCode.networkError,
        message: '网络请求失败：${e.message}',
        retryable: true,
      );
    } catch (e) {
      report(error:e);
      rethrow;
    }

    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (response.bodyBytes.isNotEmpty) {
      try {
        final parsed = jsonDecode(utf8.decode(response.bodyBytes));
        if (parsed is Map<String, dynamic>) {
          decoded = parsed;
        }
      } catch (_) {
        // 非 JSON 响应继续走下方状态码映射。
      }
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      report(status:response.statusCode);
      return decoded;
    }

    final error = parseErrorResponse(response.statusCode, decoded);
    report(error:error, status:response.statusCode);
    throw error;
  }

  /// 将服务端非 2xx JSON 响应统一映射为 [ApiException]。
  static ApiException parseErrorResponse(
    int statusCode,
    Map<String, dynamic> decoded,
  ) {
    final errObj = decoded['error'];
    if (errObj is Map<String, dynamic>) {
      final code = ApiErrorCode.fromWire(errObj['code']?.toString());
      final serverMessage = (errObj['message'] ?? '').toString().trim();
      final retryable = errObj['retryable'] == true ||
          code == ApiErrorCode.livekitUnavailable ||
          code == ApiErrorCode.internalError ||
          code == ApiErrorCode.rateLimited;
      return ApiException(
        code: code,
        message: serverMessage.isNotEmpty ? serverMessage : code.friendlyMessage,
        statusCode: statusCode,
        retryable: retryable,
      );
    }

    final fallbackCode = switch (statusCode) {
      400 => ApiErrorCode.invalidInput,
      401 => ApiErrorCode.unauthorized,
      403 => ApiErrorCode.forbiddenHostOnly,
      404 => ApiErrorCode.roomNotFound,
      409 => ApiErrorCode.roomFull,
      429 => ApiErrorCode.rateLimited,
      503 => ApiErrorCode.livekitUnavailable,
      >= 500 => ApiErrorCode.internalError,
      _ => ApiErrorCode.unknown,
    };
    return ApiException(
      code: fallbackCode,
      message: fallbackCode.friendlyMessage,
      statusCode: statusCode,
      retryable: statusCode >= 500 || statusCode == 429,
    );
  }

  /// `GET /healthz`
  Future<ServerHealth> checkHealth(String serverUrl) async {
    final data = await _requestJson('GET', _buildUri(serverUrl, '/healthz'));
    return ServerHealth.fromJson(data);
  }

  /// `POST /api/v1/rooms`
  Future<RoomSessionData> createRoom({
    required String serverUrl,
    required String nickname,
    required String clientId,
    String? roomName,
    String? createSecret,
  }) async {
    final headers = <String, String>{
      if (createSecret != null && createSecret.trim().isNotEmpty)
        'X-Create-Secret': createSecret.trim(),
    };
    final body = <String, Object?>{
      'nickname': nickname.trim(),
      'clientId': clientId,
      'deviceKind': ?localVoiceDevice,
      if (roomName != null && roomName.trim().isNotEmpty)
        'roomName': roomName.trim(),
    };
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms'),
      headers: headers,
      body: body,
    );
    return RoomSessionData.fromJson(data, fallbackNickname: nickname.trim());
  }

  /// `POST /api/v1/rooms/join`
  Future<RoomSessionData> joinRoom({
    required String serverUrl,
    required String inviteCode,
    required String nickname,
    required String clientId,
  }) async {
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/join'),
      body: <String, Object?>{
        'inviteCode': inviteCode.trim(),
        'nickname': nickname.trim(),
        'clientId': clientId,
        'deviceKind': ?localVoiceDevice,
      },
    );
    return RoomSessionData.fromJson(data, fallbackNickname: nickname.trim());
  }

  Future<String> displayAudioToken(String server, String session) async {
    final data = await _requestJson(
      'POST',
      _buildUri(server, '/api/v1/sessions/display-audio'),
      headers: {'Authorization': 'Bearer $session'},
    );
    final token = data['livekitToken'];
    if (token is! String || token.isEmpty) {
      throw StateError('Missing display audio grant');
    }
    return token;
  }

  /// `POST /api/v1/sessions/renew`
  Future<RoomSessionData> renewSession({
    required String serverUrl,
    required String sessionToken,
    required String fallbackNickname,
  }) async {
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/sessions/renew'),
      headers: <String, String>{
        'Authorization': 'Bearer $sessionToken',
      },
    );
    return RoomSessionData.fromJson(data, fallbackNickname: fallbackNickname);
  }

  /// `GET /api/v1/rooms/:roomId/state`
  Future<RoomServerSnapshot> getRoomState({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
    bool checkVoice = false,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    final state = _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/state');
    final data = await _requestJson(
      'GET',
      checkVoice ? state.replace(queryParameters: {'checkVoice': '1'}) : state,
      headers: <String, String>{
        'Authorization': 'Bearer $sessionToken',
      },
    );
    return RoomServerSnapshot.fromJson(data);
  }

  /// `POST /api/v1/rooms/:roomId/leave`
  Future<void> leaveRoom({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/leave'),
      headers: <String, String>{
        'Authorization': 'Bearer $sessionToken',
      },
    );
  }

  /// `POST /api/v1/rooms/:roomId/lock`
  Future<bool> setRoomLocked({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
    required bool locked,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/lock'),
      headers: <String, String>{'Authorization': 'Bearer $sessionToken'},
      body: <String, Object?>{'locked': locked},
    );
    return data['isLocked'] == true;
  }

  /// `POST /api/v1/rooms/:roomId/invite/rotate`
  Future<({String inviteCode, String inviteLink})> rotateInvite({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/invite/rotate'),
      headers: <String, String>{'Authorization': 'Bearer $sessionToken'},
    );
    return (
      inviteCode: (data['inviteCode'] ?? '').toString(),
      inviteLink: (data['inviteLink'] ?? '').toString(),
    );
  }

  /// `POST /api/v1/rooms/:roomId/invite/revoke`
  Future<void> revokeInvite({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/invite/revoke'),
      headers: <String, String>{'Authorization': 'Bearer $sessionToken'},
    );
  }

  /// `POST /api/v1/rooms/:roomId/kick`
  Future<void> kickParticipant({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
    required String targetParticipantId,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/kick'),
      headers: <String, String>{'Authorization': 'Bearer $sessionToken'},
      body: <String, Object?>{'targetParticipantId': targetParticipantId},
    );
  }

  /// `POST /api/v1/rooms/:roomId/mute`
  Future<bool> setParticipantHostMuted({
    required String serverUrl,
    required String roomId,
    required String sessionToken,
    required String targetParticipantId,
    required bool muted,
  }) async {
    final encodedRoom = Uri.encodeComponent(roomId);
    final data = await _requestJson(
      'POST',
      _buildUri(serverUrl, '/api/v1/rooms/$encodedRoom/mute'),
      headers: <String, String>{'Authorization': 'Bearer $sessionToken'},
      body: <String, Object?>{
        'targetParticipantId': targetParticipantId,
        'muted': muted,
      },
    );
    return data['isHostMuted'] == true;
  }
}
