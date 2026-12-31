import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

final directNetwork = DirectNetwork(
  const String.fromEnvironment('TUOMENG_DEFAULT_SERVER'),
  const String.fromEnvironment('TUOMENG_GATEWAY_IPV4'),
);

typedef VoiceRoute = ({
  InternetAddress local,
  int index,
  InternetAddress gateway,
});

enum AndroidRouteStatus { checking, system, physical, fallback }

/// Replace only the old connection pool. Uploads already writing to it may
/// finish; a room admission POST is never replayed automatically.
class AndroidServiceClient extends http.BaseClient {
  AndroidServiceClient(this.network);

  final DirectNetwork network;
  HttpClient? _pool;
  late IOClient _client;
  int _revision = -1;
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await network.prepareRequest(request.method, request.url);
    if (_closed) throw http.ClientException('Client closed', request.url);
    if (_revision != network._revision) {
      _pool?.close(force: false);
      _client = IOClient(_pool = HttpClient());
      _revision = network._revision;
    }
    return _client.send(request);
  }

  @override
  void close() {
    _closed = true;
    _pool?.close(force: true);
  }
}

/// The optional compatibility endpoint speaks only to this service's SFU.
/// One authenticated stream per peer, with normal hostname verification.
Future<WebSocket> connectVoiceStream(
  Uri service,
  VoiceRoute route,
  String ticket,
) async {
  // This exact existing HTTPS route also accepts WebSocket upgrades.
  // Ordinary GET/POST requests never carry a voice ticket.
  final path = '${service.path.replaceFirst(RegExp(r'/+$'), '')}-download';
  if (service.scheme != 'https' ||
      service.host.isEmpty ||
      service.port != 443 ||
      service.userInfo.isNotEmpty ||
      ticket.isEmpty) {
    throw const SocketException('Missing voice endpoint');
  }
  final url = Uri(scheme: 'wss', host: service.host, port: 443, path: path);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  var attempted = false;
  client.connectionFactory = (request, proxy, port) async {
    final uri = effectiveHttpUri(request);
    if (attempted ||
        proxy != null ||
        uri.scheme != 'https' ||
        uri.host != url.host ||
        uri.port != 443 ||
        uri.path != path) {
      throw const SocketException('Unexpected voice endpoint');
    }
    attempted = true;
    final socket = await Socket.connect(
      route.gateway,
      443,
      sourceAddress: route.local,
      timeout: const Duration(milliseconds: 900),
    );
    try {
      final secure = await SecureSocket.secure(
        socket,
        host: url.host,
      ).timeout(const Duration(milliseconds: 1200));
      return ConnectionTask.fromSocket<Socket>(
        Future.value(secure),
        secure.destroy,
      );
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  };
  try {
    return await WebSocket.connect(
      url.toString(),
      headers: {HttpHeaders.authorizationHeader: 'Bearer $ticket'},
      compression: CompressionOptions.compressionOff,
      customClient: client,
    ).timeout(const Duration(milliseconds: 2400));
  } finally {
    client.close(force: true);
  }
}

InternetAddress? publicGateway(String hint) {
  final ip = InternetAddress.tryParse(hint);
  if (ip == null ||
      ip.type != InternetAddressType.IPv4 ||
      ip.isLoopback ||
      ip.isLinkLocal ||
      ip.isMulticast) {
    return null;
  }
  final b = ip.rawAddress;
  if (b[0] == 0 ||
      b[0] >= 224 ||
      b[0] == 10 ||
      (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
      (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
      (b[0] == 192 && b[1] == 168) ||
      (b[0] == 198 && (b[1] == 18 || b[1] == 19))) {
    return null;
  }
  return ip;
}

/// dart:io converts a WebSocket URL without an explicit port to HTTP(S)
/// with port 0. HttpClient resolves that sentinel for its own dialer, but
/// passes the original URI to findProxy and custom connection factories.
Uri effectiveHttpUri(Uri uri) {
  if (uri.port != 0) return uri;
  if (uri.scheme == 'https') {
    return uri.replace(port: HttpClient.defaultHttpsPort);
  }
  if (uri.scheme == 'http') {
    return uri.replace(port: HttpClient.defaultHttpPort);
  }
  return uri;
}

/// Applies to this process only. Invites, chat links and redirects never
/// supply the address used for a direct TLS connection or a voice route.
class DirectNetwork extends HttpOverrides {
  DirectNetwork(String service, String hint)
    : endpoint = Uri.tryParse(service),
      gateway = publicGateway(hint);
  final Uri? endpoint;
  final InternetAddress? gateway;
  final enabled = ValueNotifier(true);
  final androidStatus = ValueNotifier(AndroidRouteStatus.checking);
  int _revision = 0, _selection = 0;
  VoiceRoute? _androidRoute;
  bool get canPreferVoice =>
      (Platform.isWindows && gateway != null) ||
      (Platform.isAndroid && _androidRoute != null);
  static const _platform = MethodChannel('tuomeng/network');
  static const _key = 'preferDirectV1';
  bool get supported =>
      (Platform.isWindows || Platform.isAndroid) &&
      endpoint?.scheme == 'https' &&
      endpoint!.host.isNotEmpty &&
      endpoint!.port == 443;
  bool matches(Uri uri) {
    final target = endpoint;
    if (!enabled.value ||
        target == null ||
        target.scheme != 'https' ||
        target.host.isEmpty ||
        target.host != uri.host ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 443) ||
        target.port != 443 ||
        !{'https', 'wss'}.contains(uri.scheme)) {
      return false;
    }
    final root = target.path.replaceFirst(RegExp(r'/+$'), '');
    return uri.path == root ||
        uri.path.startsWith('$root/') ||
        uri.path == '$root-signal' ||
        uri.path.startsWith('$root-signal/');
  }

  Future<void> install() async {
    if (!supported) return;
    try {
      enabled.value =
          (await SharedPreferences.getInstance()).getBool(_key) ?? true;
    } catch (_) {
      /* A preference read must not prevent login. */
    }
    HttpOverrides.global = this;
    if (Platform.isAndroid) {
      _platform.setMethodCallHandler((call) async {
        if (call.method == 'routeChanged') applyAndroidReport(call.arguments);
      });
    }
    await _configureAndroid();
  }

  Future<void> change(bool prefer) async {
    enabled.value = prefer;
    await _configureAndroid();
    try {
      await (await SharedPreferences.getInstance()).setBool(
        _key,
        enabled.value,
      );
    } catch (_) {
      /* Still applies for this run. */
    }
  }

  bool isVoiceAdmission(String method, Uri uri) {
    final service = endpoint;
    if (method != 'POST' ||
        service == null ||
        uri.scheme != 'https' ||
        service.host != uri.host ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    final root = service.path.replaceFirst(RegExp(r'/+$'), '');
    if (!uri.path.startsWith('$root/api/v1/')) return false;
    final path = uri.path.substring(root.length);
    return path == '/api/v1/rooms' ||
        path == '/api/v1/rooms/join' ||
        RegExp(r'^/api/v1/spaces/[^/]+/voice$').hasMatch(path);
  }

  Future<void> prepareRequest(String method, Uri uri) async {
    if (!isVoiceAdmission(method, uri)) return;
    // Even with the preference off, do not reuse pre-handover sockets.
    _revision++;
    if (enabled.value) await _configureAndroid();
  }

  // Neither mode nor local addresses are sent to teammates or persisted.
  void applyAndroidReport(Object? value) {
    _revision++;
    _androidRoute = null;
    final report = value is Map ? value : const {};
    final mode = enabled.value ? report['mode'] : 'system';
    if (mode == 'physical') {
      final local = InternetAddress.tryParse('${report['local']}');
      final target = publicGateway('${report['gateway']}');
      if (local != null &&
          local.type == InternetAddressType.IPv4 &&
          !local.isLoopback &&
          !local.isLinkLocal &&
          !local.isMulticast &&
          local.rawAddress.first != 0 &&
          target != null &&
          target != local) {
        _androidRoute = (local: local, index: 0, gateway: target);
      }
    }
    androidStatus.value = switch (mode) {
      'system' => AndroidRouteStatus.system,
      'physical' => AndroidRouteStatus.physical,
      'checking' => AndroidRouteStatus.checking,
      _ => AndroidRouteStatus.fallback,
    };
  }

  Future<void> _configureAndroid() async {
    if (!Platform.isAndroid || !supported) return;
    final id = ++_selection;
    applyAndroidReport(const {'mode': 'checking'});
    try {
      final report = await _platform
          .invokeMethod<Object>('configureDirect', {
            'enabled': enabled.value,
            'host': endpoint!.host,
            'basePath': endpoint!.path,
          })
          .timeout(const Duration(seconds: 3));
      if (id == _selection) applyAndroidReport(report);
    } catch (_) {
      if (id == _selection) applyAndroidReport(null);
    }
  }

  Future<List<VoiceRoute>> _routes() async {
    final ip = gateway;
    if (!enabled.value || !Platform.isWindows || ip == null) return const [];
    try {
      final ids = await _platform
          .invokeListMethod<int>('physicalInterfaces')
          .timeout(const Duration(milliseconds: 500));
      if (ids == null || ids.isEmpty) return const [];
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      // Leave machines with only ordinary physical connections on native ICE.
      if (interfaces.every((n) => ids.contains(n.index))) return const [];
      return [
        for (final index in ids)
          for (final n in interfaces)
            if (n.index == index)
              for (final local in n.addresses)
                if (!local.isLoopback &&
                    !local.isLinkLocal &&
                    local.type == InternetAddressType.IPv4)
                  (local: local, index: index, gateway: ip),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<VoiceRoute?> forVoice(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !matches(uri)) return null;
    if (_androidRoute != null) return _androidRoute;
    final routes = await _routes();
    return enabled.value ? routes.firstOrNull : null;
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (request) {
      final uri = effectiveHttpUri(request);
      return matches(uri) ? 'DIRECT' : HttpClient.findProxyFromEnvironment(uri);
    };
    if (Platform.isWindows && gateway != null) {
      client.connectionFactory = (request, proxyHost, proxyPort) async {
        // Resolve before branching: the system fallback also opens a socket.
        final uri = effectiveHttpUri(request);
        if (proxyHost != null) {
          return Socket.startConnect(proxyHost, proxyPort ?? uri.port);
        }
        if (uri.scheme == 'http') {
          return Socket.startConnect(uri.host, uri.port);
        }
        if (uri.scheme != 'https') {
          throw UnsupportedError('Unsupported connection scheme');
        }
        if (matches(uri)) {
          for (final route in (await _routes()).take(2)) {
            if (!enabled.value) break;
            Socket? socket;
            try {
              socket = await Socket.connect(
                route.gateway,
                uri.port,
                sourceAddress: route.local,
                timeout: const Duration(milliseconds: 900),
              );
              // connectionFactory must return a *secure* socket for https.
              // Never replace the TLS identity with the numeric routing hint.
              final secure = await SecureSocket.secure(
                socket,
                host: uri.host,
                context: context,
              ).timeout(const Duration(milliseconds: 1500));
              return ConnectionTask.fromSocket<Socket>(
                Future.value(secure),
                secure.destroy,
              );
            } catch (_) {
              socket?.destroy();
            }
          }
        }
        return SecureSocket.startConnect(uri.host, uri.port, context: context);
      };
    }
    return client;
  }
}
