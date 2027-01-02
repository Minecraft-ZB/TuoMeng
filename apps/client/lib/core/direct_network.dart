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
) => retryVoiceConnect(() => _connectVoiceStream(service, route, ticket));

/// One lost SYN may otherwise pin a long call to a slower route. Retry only
/// transient dial errors. Authentication is owned by VoiceTicket, and a
/// certificate failure is final. Keep both attempts inside the ICE deadline.
Future<T> retryVoiceConnect<T>(Future<T> Function() dial) async {
  final elapsed = Stopwatch()..start();
  try {
    return await dial();
  } catch (error) {
    if ((error is! SocketException && error is! TimeoutException) ||
        elapsed.elapsedMilliseconds > 1650) {
      rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 60));
    return dial();
  }
}

Future<WebSocket> _connectVoiceStream(
  Uri service,
  VoiceRoute route,
  String ticket,
) async {
  // This exact existing HTTPS route also accepts WebSocket upgrades.
  // Ordinary GET/POST requests never carry a voice ticket.
  final root = service.path.replaceFirst(RegExp(r'/+$'), '');
  final path = root.isEmpty ? '/download' : '$root-download';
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
      timeout: const Duration(milliseconds: 1350),
    );
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final secure = await SecureSocket.secure(
        socket,
        host: url.host,
      ).timeout(const Duration(milliseconds: 1550));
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
    ).timeout(const Duration(milliseconds: 2750));
  } finally {
    client.close(force: true);
  }
}

/// Race physical connections only if there is a choice. A dead low-metric
/// Ethernet adapter must not hide a usable Wi-Fi route.
Future<VoiceRoute?> chooseVoiceRoute(
  List<VoiceRoute> routes,
  Future<bool> Function(VoiceRoute) probe,
) async {
  if (routes.length <= 1) return routes.firstOrNull;
  final winner = Completer<VoiceRoute?>();
  var left = routes.length;
  Future<void> check(VoiceRoute route) async {
    try {
      if (await probe(route).timeout(const Duration(milliseconds: 1700)) &&
          !winner.isCompleted) {
        winner.complete(route);
      }
    } catch (_) {
      // An interface can disappear between enumeration and handshaking.
    } finally {
      if (--left == 0 && !winner.isCompleted) winner.complete(null);
    }
  }

  for (final route in routes) {
    unawaited(check(route));
  }
  return winner.future;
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
  DirectNetwork(
    String service,
    String hint, {
    Future<List<InternetAddress>> Function(String name)? resolve,
    Future<String?> Function(Uri target)? routeRequest,
  }) : endpoint = Uri.tryParse(service),
       gateway = publicGateway(hint),
       _routeRequest = routeRequest,
       _resolve =
           resolve ??
           ((host) =>
               InternetAddress.lookup(host, type: InternetAddressType.IPv4));
  final Uri? endpoint;
  final InternetAddress? gateway;
  final Future<List<InternetAddress>> Function(String name) _resolve;
  final Future<String?> Function(Uri target)? _routeRequest;
  Future<InternetAddress?>? _loadingHint;
  InternetAddress? _hint;
  DateTime? _hintExpires;
  Future<InternetAddress?>? _resolving;
  InternetAddress? _resolved;
  DateTime? _expires;
  final enabled = ValueNotifier(true);
  final androidStatus = ValueNotifier(AndroidRouteStatus.checking);
  int _revision = 0, _selection = 0;
  VoiceRoute? _androidRoute;
  InternetAddress? _androidSystemLocal;
  Future<VoiceRoute?>? _selecting;
  VoiceRoute? _lastGood;
  DateTime? _lastGoodAt;
  bool get canPreferVoice =>
      enabled.value &&
      (Platform.isWindows || Platform.isAndroid || Platform.isIOS);
  static const _platform = MethodChannel('tuomeng/network');
  static const _key = 'preferDirectV1';
  bool get supported =>
      (Platform.isWindows || Platform.isAndroid) &&
      endpoint?.scheme == 'https' &&
      endpoint!.host.isNotEmpty &&
      endpoint!.userInfo.isEmpty &&
      !endpoint!.hasQuery &&
      !endpoint!.hasFragment &&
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
    _invalidateRoutes();
    if (enabled.value) await _configureAndroid();
  }

  void _invalidateRoutes() {
    _revision++;
    _expires = null;
    _resolving = null;
    _selecting = null;
    _lastGoodAt = null;
    _lastGood = null;
  }

  // Neither mode nor local addresses are sent to teammates or persisted.
  void applyAndroidReport(Object? value) {
    _invalidateRoutes();
    _androidRoute = null;
    _androidSystemLocal = null;
    final report = value is Map ? value : const {};
    final mode = enabled.value ? report['mode'] : 'system';
    if (enabled.value && mode == 'system') {
      // This address comes from the currently validated ordinary Android
      // default network. A stale VPN or blocked network never qualifies.
      final local = InternetAddress.tryParse('${report['systemLocal']}');
      if (local != null &&
          local.type == InternetAddressType.IPv4 &&
          !local.isLoopback &&
          !local.isLinkLocal &&
          !local.isMulticast &&
          local.rawAddress.first != 0) {
        _androidSystemLocal = local;
      }
    }
    if (mode == 'physical') {
      final local = InternetAddress.tryParse('${report['local']}');
      final target = publicGateway('${report['gateway']}');
      if (local != null &&
          local.type == InternetAddressType.IPv4 &&
          !local.isLoopback &&
          !local.isLinkLocal &&
          !local.isMulticast &&
          local.rawAddress.first != 0 &&
          target != local) {
        if (target != null) {
          _androidRoute = (local: local, index: 0, gateway: target);
        } else if (supported || _routeRequest != null) {
          // The native probe passed TLS on this network, but its DNS can
          // still be synthetic. Retain the interface, not the fake address.
          _androidSystemLocal = local;
        }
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
    if (!enabled.value || androidStatus.value == AndroidRouteStatus.checking) {
      applyAndroidReport(const {'mode': 'checking'});
    }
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

  Future<InternetAddress?> _gatewayForVoice() {
    if (_expires?.isAfter(DateTime.now()) == true) {
      return Future.value(_resolved);
    }
    final revision = _revision;
    return _resolving ??= _resolveService(revision).whenComplete(() {
      if (revision == _revision) _resolving = null;
    });
  }

  Future<String?> _requestServiceHint(Uri target) async {
    // Bypass this override to avoid a recursive connectionFactory. This
    // bootstrap may use the system route, but never a supplied proxy URL.
    // Only a small, credential-free, same-origin HTTPS request is allowed.
    final client = super.createHttpClient(null)
      ..connectionTimeout = const Duration(milliseconds: 1100)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(target);
      request.followRedirects = false;
      request.headers.set('X-TuoMeng-Route', '1');
      final response = await request.close().timeout(
        const Duration(milliseconds: 1450),
      );
      final valid =
          response.statusCode == HttpStatus.ok && response.redirects.isEmpty;
      await response.listen(null).cancel();
      return valid ? response.headers.value('X-TuoMeng-Gateway') : null;
    } finally {
      client.close(force: true);
    }
  }

  Future<InternetAddress?> _trustedHint() async {
    final service = endpoint;
    if (service == null ||
        (!supported && _routeRequest == null) ||
        service.scheme != 'https' ||
        service.port != 443 ||
        service.host.isEmpty ||
        service.userInfo.isNotEmpty ||
        service.hasQuery ||
        service.hasFragment) {
      return null;
    }
    if (_hintExpires?.isAfter(DateTime.now()) == true) return _hint;
    // This cache belongs to this one fixed authority, survives a NIC change
    // and never leaves the process. All TLS dials still verify the hostname.
    final root = service.path.replaceFirst(RegExp(r'/+$'), '');
    final target = service.replace(path: '$root/api/v1/auth/options');
    return _loadingHint ??= Future<InternetAddress?>(() async {
      String? value;
      try {
        value = await (_routeRequest ?? _requestServiceHint)(
          target,
        ).timeout(const Duration(milliseconds: 2300));
      } catch (_) {
        // Old deployments may not publish an address. Normal ICE still runs.
      }
      _hint = publicGateway(value ?? '');
      _hintExpires = DateTime.now().add(
        Duration(seconds: _hint == null ? 8 : 600),
      );
      return _hint;
    }).whenComplete(() => _loadingHint = null);
  }

  Future<InternetAddress?> _resolveService(int revision) async {
    final host = endpoint?.host;
    if (host == null || host.isEmpty) return null;
    InternetAddress? serviceAddress;
    try {
      final addresses = await _resolve(
        host,
      ).timeout(const Duration(milliseconds: 1200));
      serviceAddress = addresses
          .map((a) => publicGateway(a.address))
          .whereType<InternetAddress>()
          .firstOrNull;
    } catch (_) {
      // Fall back only to the trusted build-time hint on synthetic or failed DNS.
    }
    if (revision != _revision || !enabled.value) return null;
    final address = serviceAddress ?? gateway ?? await _trustedHint();
    if (revision != _revision || !enabled.value) return null;
    _resolved = address;
    _expires = DateTime.now().add(
      Duration(seconds: serviceAddress == null ? 5 : 30),
    );
    return _resolved;
  }

  Future<List<VoiceRoute>> _routes({bool voice = false}) async {
    if (!enabled.value) return const [];
    final system = _androidSystemLocal;
    if (!Platform.isWindows && !Platform.isIOS && system == null) {
      return const [];
    }
    final ip = await _gatewayForVoice();
    if (ip == null) return const [];
    if (system != null) {
      return system == ip ? const [] : [(local: system, index: 0, gateway: ip)];
    }
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      final ids = Platform.isIOS
          ? [
              for (final n in interfaces)
                if (n.name == 'en0' || n.name.startsWith('pdp_ip')) n.index,
            ]
          : await _platform
                .invokeListMethod<int>('physicalInterfaces')
                .timeout(const Duration(milliseconds: 500));
      if (ids == null || ids.isEmpty) return const [];
      // Normal HTTP can use native routing. Voice still needs the 443 path
      // when a cellular network or router filters both native media ports.
      if (!voice &&
          ip != gateway &&
          ip != _hint &&
          interfaces.every((n) => ids.contains(n.index))) {
        return const [];
      }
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
    // An Android network change may arrive while DNS or the TCP race is
    // pending. Re-evaluate once and never bind a new call to the old NIC.
    for (var attempt = 0; attempt < 2 && enabled.value; attempt++) {
      if (_androidRoute != null) return _androidRoute;
      final revision = _revision;
      final choice = await (_selecting ??= _choose(revision).whenComplete(() {
        if (revision == _revision) _selecting = null;
      }));
      if (revision == _revision && enabled.value) return choice;
    }
    return null;
  }

  Future<VoiceRoute?> _choose(int revision) async {
    final routes = await _routes(voice: true);
    if (_lastGoodAt != null &&
        routes.contains(_lastGood) &&
        DateTime.now().difference(_lastGoodAt!) < const Duration(seconds: 10)) {
      return _lastGood;
    }
    final picked = await chooseVoiceRoute(routes, (route) async {
      Socket? socket;
      SecureSocket? secure;
      try {
        socket = await Socket.connect(
          route.gateway,
          443,
          sourceAddress: route.local,
          timeout: const Duration(milliseconds: 1120),
        );
        secure = await SecureSocket.secure(
          socket,
          host: endpoint!.host,
        ).timeout(const Duration(milliseconds: 1300));
        return true;
      } finally {
        secure?.destroy();
        if (secure == null) socket?.destroy();
      }
    });
    if (picked != null && routes.length > 1 && revision == _revision) {
      _lastGood = picked;
      _lastGoodAt = DateTime.now();
    }
    return picked;
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (request) {
      final uri = effectiveHttpUri(request);
      return matches(uri) ? 'DIRECT' : HttpClient.findProxyFromEnvironment(uri);
    };
    if (Platform.isWindows && supported) {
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
          final routes = await _routes();
          if (_lastGood != null && routes.contains(_lastGood)) {
            routes.remove(_lastGood);
            routes.insert(0, _lastGood!);
          }
          for (final route in routes.take(3)) {
            if (!enabled.value) break;
            Socket? socket;
            try {
              socket = await Socket.connect(
                route.gateway,
                uri.port,
                sourceAddress: route.local,
                timeout: const Duration(milliseconds: 1350),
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
