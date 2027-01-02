import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
// Native peer construction mirrors flutter_webrtc 1.8.0. Keep this boundary
// isolated until it exposes a per-peer interface preference.
// ignore: implementation_imports
import 'package:flutter_webrtc/src/native/rtc_peerconnection_impl.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
// ignore: implementation_imports
import 'package:livekit_client/src/core/engine.dart';

import 'direct_network.dart';
import 'voice_route_recovery.dart';
import 'diagnostics.dart';

void _reportRoute(String route, {Object? failure}) {
  Diagnostics.instance?.route = route;
  Diagnostics.event('network.route', {
    'category': 'voice',
    'phase': failure == null ? 'changed' : 'failed',
    'route': route,
    if (failure != null) 'code': Diagnostics.code(failure),
  }, level: failure == null ? 'info' : 'warn');
}

Future<lk.Room> createVoiceRoom(
  String url,
  VoiceTicket ticket,
  lk.RoomOptions options, {
  required void Function() fallback,
  void Function()? onStream,
  void Function(String)? onRoute,
  String? displayAudioTrack,
}) async {
  final service = Uri.tryParse(url);
  final direct = directNetwork.canPreferVoice && service != null &&
      directNetwork.matches(service);
  if (displayAudioTrack != null &&
      (!Platform.isAndroid || displayAudioTrack.isEmpty)) {
    throw StateError('Invalid isolated playback device');
  }
  if (!direct && displayAudioTrack == null) {
    _reportRoute('system');
    onRoute?.call('系统线路');
    return lk.Room(roomOptions: options);
  }
  final paths = VoicePathLabels(onRoute);
  // ignore: invalid_use_of_internal_member
  final engine = Engine(
    roomOptions: options,
    connectOptions: const lk.ConnectOptions(autoSubscribe:false),
    peerConnectionCreate: (config, [constraints = const {}]) async {
      // Re-enumerate on each peer creation, including a full reconnect.
      final route = direct ? await directNetwork.forVoice(url) : null;
      final Map<String, dynamic> peerConfig = {
        ...config,
        'tuomengDisplayAudio': ?displayAudioTrack,
      };
      if (route == null) {
        if (displayAudioTrack == null) _reportRoute('system');
        final peer = await rtc.createPeerConnection(peerConfig, constraints);
        paths.set(Object(), 'system');
        // A network switch can make a physical route available later.
        fallback();
        return peer;
      }
      if (displayAudioTrack == null) _reportRoute('physical');
      final response = await rtc.WebRTC.invokeMethod('createPeerConnection', {
        'configuration': peerConfig,
        'constraints': constraints.isNotEmpty
            ? constraints
            : {
                'mandatory': <String, dynamic>{},
                'optional': [
                  {'DtlsSrtpKeyAgreement': true},
                ],
              },
      });
      final id = response['peerConnectionId'] as String;
      paths.set(id, 'pending');
      return _PhysicalPeer(
        id,
        peerConfig,
        route,
        () => ticket.connect((grant) =>
            connectVoiceStream(directNetwork.endpoint!, route, grant)),
        fallback,
        onStream,
        (value) => paths.set(id, value),
      );
    },
  );
  return lk.Room(roomOptions: options, engine: engine);
}

// Publisher and subscriber may choose different transports. Do not let the
// last event overwrite the other direction or label a TCP path as UDP.
class VoicePathLabels {
  VoicePathLabels(this.onChange);
  final void Function(String)? onChange;
  final _active = <Object, String>{};
  void set(Object id, String? route) {
    if (route == null) {
      _active.remove(id);
    } else {
      _active[id] = route;
    }
    final routes = _active.values.toSet();
    final labels = [
      if (routes.contains('udp')) 'UDP 直连',
      if (routes.contains('websocket')) 'HTTPS 直连（备用）',
      if (routes.contains('system')) '系统线路',
    ];
    onChange?.call(labels.isEmpty ? '正在检测' : labels.join(' / '));
  }
}

const _voicePort = 7882;

/// Rewrite only the configured LiveKit UDP host. Its matching TCP host is a
/// fallback, never a payload destination for the UDP transport.
bool isGatewayCandidate(String candidate, VoiceRoute route) =>
    _gatewayHost(candidate, route, 'udp', _voicePort);

bool _isGatewayTcp(String candidate, VoiceRoute route) =>
    _gatewayHost(candidate, route, 'tcp', 7881);

bool _gatewayHost(
  String candidate,
  VoiceRoute route,
  String protocol,
  int port,
) {
  final p = candidate.trim().split(RegExp(r'\s+'));
  return p.length >= 8 &&
      p[0].startsWith('candidate:') &&
      p[1] == '1' &&
      p[2].toLowerCase() == protocol &&
      int.tryParse(p[3]) != null &&
      p[4] == route.gateway.address &&
      p[5] == '$port' &&
      p[6] == 'typ' &&
      p[7] == 'host';
}

/// A zero send result means the OS hasn't accepted this datagram. On
/// Windows this is common for consecutive packets of a video keyframe.
/// Keep their order, arm one write notification and never build up old media.
class VoiceDatagramWriter {
  VoiceDatagramWriter(this._send, this._ready, {int Function()? now})
      : _now = now ?? _clock;
  static final _watch = Stopwatch()..start();
  static int _clock() => _watch.elapsedMilliseconds;
  final int Function(List<int>, bool) _send;
  final void Function() _ready;
  final int Function() _now;
  final _queue = ListQueue<(List<int>, bool, int)>();
  int get pending => _queue.length;

  void send(List<int> data, {required bool upstream}) {
    if (data.isEmpty) return;
    if (_queue.isEmpty && _send(data, upstream) != 0) return;
    if (_queue.length >= 96) _queue.removeFirst();
    _queue.addLast((data, upstream, _now()));
    if (_queue.length == 1) _ready();
  }

  void writable() {
    while (_queue.isNotEmpty) {
      final (data, upstream, time) = _queue.first;
      if (_now() - time <= 60 && _send(data, upstream) == 0) {
        _ready();
        return;
      }
      _queue.removeFirst();
    }
  }

  void clear() => _queue.clear();
}

/// An extra ICE path, per peer, with one local WebRTC socket and one fixed
/// server endpoint. No packet inspection, persistent state or shared listener.
/// The original WebRTC stack authenticates ICE and encrypts/decrypts media.
class VoiceDatagramPath {
  VoiceDatagramPath._(this._socket, this.route, this._connect) {
    _socket.writeEventsEnabled = false;
    _socket.listen(_handle, onError: (Object _) => _socketError());
  }
  final VoiceRoute route;
  final RawDatagramSocket _socket;
  late final _writer = VoiceDatagramWriter((data, upstream) {
    if (upstream) {
      if (_udpBlocked || _stream != null) return data.length;
      return _socket.send(data, route.gateway, _voicePort);
    }
    return _socket.send(data, route.local, _peerPort!);
  }, _armWrite);
  Timer? _retryWrite;
  bool _retrying = false;

  void _armWrite() {
    if (!_retrying) {
      _socket.writeEventsEnabled = true;
      return;
    }
    // Winsock may signal "writable" before an overlapped send completes.
    // Yield to incoming voice and UI instead of spinning on repeated events.
    _retryWrite ??= Timer(const Duration(milliseconds: 1), () {
      _retryWrite = null;
      if (!_closed) _socket.writeEventsEnabled = true;
    });
  }
  final Future<WebSocket> Function()? _connect;
  Timer? _compatibility;
  WebSocket? _stream;
  bool _udpConfirmed = false;
  bool _udpBlocked = false, _streamAttempted = false;
  int? _peerPort;
  bool _closed = false;
  int get port => _socket.port;
  bool get closed => _closed;
  void Function()? onUnavailable;
  void Function()? onStream;
  void Function(String)? onRoute;

  static Future<VoiceDatagramPath> open(
    VoiceRoute route, {
    Future<WebSocket> Function()? connect,
  }) async {
    final socket = await RawDatagramSocket.bind(
      route.local,
      0,
      reuseAddress: false,
    );
    // Absorb short keyframe bursts without losing concurrent audio or ICE.
    if (Platform.isWindows || Platform.isAndroid) {
      for (final option in Platform.isWindows ? [0x1002, 0x1001] : [8, 7]) {
        try {
          socket.setRawOption(RawSocketOption.fromInt(
            RawSocketOption.levelSocket, option, 1024 * 1024));
        } on SocketException {
          // The OS can keep its default on devices with a lower limit.
        }
      }
    }
    if (Platform.isWindows) {
      try {
        // Winsock IP_UNICAST_IF takes an interface index in network byte order.
        final index = ByteData(4)..setUint32(0, route.index, Endian.big);
        socket.setRawOption(
          RawSocketOption(
            RawSocketOption.levelIPv4,
            31,
            index.buffer.asUint8List(),
          ),
        );
      } catch (_) {
        // Source binding still applies on systems without this option.
      }
    }
    return VoiceDatagramPath._(socket, route, connect);
  }

  // Some networks report a UDP error immediately rather than dropping packets.
  // The same local socket can still serve data from the HTTPS fallback.
  void _socketError() {
    if (!_closed &&
        _peerPort != null &&
        !_udpConfirmed &&
        _stream == null &&
        _connect != null &&
        !_udpBlocked) {
      _udpBlocked = true;
      _compatibility?.cancel();
      unawaited(_tryStream());
    } else {
      close();
    }
  }

  Future<void> _tryStream() async {
    if (_closed || _udpConfirmed || _connect == null || _streamAttempted) {
      return;
    }
    _streamAttempted = true;
    try {
      final stream = await _connect();
      if (_closed || _udpConfirmed) {
        unawaited(stream.close());
        return;
      }
      _stream = stream;
      _reportRoute('websocket');
      onRoute?.call('websocket');
      onStream?.call();
      stream.listen(
        (data) {
          if (!_closed &&
              data is List<int> &&
              data.isNotEmpty &&
              data.length <= 8192) {
            try {
              _writer.send(data, upstream: false);
            } on SocketException {
              close();
            }
          }
        },
        onError: (Object _) => close(),
        onDone: close,
      );
    } catch (e) {
      if (!_closed && !_udpConfirmed) {
        _reportRoute('fallback', failure: e);
        onUnavailable?.call();
      }
    }
  }

  void _handle(RawSocketEvent event) {
    if (_closed) return;
    if (event == RawSocketEvent.write) {
      try {
        _retrying = true;
        _writer.writable();
      } on SocketException {
        _writer.clear();
        _socketError();
      } finally {
        _retrying = false;
      }
      return;
    }
    if (event != RawSocketEvent.read) return;
    try {
      Datagram? packet;
      while ((packet = _socket.receive()) != null) {
        final data = packet!;
        if (data.address == route.local && data.port != port) {
          _peerPort ??= data.port;
          if (data.port == _peerPort) {
            final stream = _stream;
            if (stream != null) {
              if (stream.readyState == WebSocket.open) stream.add(data.data);
            } else if (!_udpBlocked) {
              _compatibility ??= Timer(
                const Duration(milliseconds: 400),
                _tryStream,
              );
              try {
                _writer.send(data.data, upstream: true);
              } on SocketException {
                _socketError();
                return;
              }
            }
          }
        } else if (data.address == route.gateway &&
            data.port == _voicePort &&
            _peerPort != null &&
            _stream == null) {
          if (!_udpConfirmed) {
            _reportRoute('udp');
            onRoute?.call('udp');
          }
          _udpConfirmed = true;
          _compatibility?.cancel();
          _writer.send(data.data, upstream: false);
        }
      }
    } on SocketException {
      close();
    }
  }

  String alternate(String original) {
    if (!isGatewayCandidate(original, route)) return original;
    final fields = original.trim().split(RegExp(r'\s+'));
    fields[0] = 'candidate:tm$port';
    fields[3] = '2130706431';
    fields[4] = route.local.address;
    fields[5] = port.toString();
    return fields.join(' ');
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _compatibility?.cancel();
    unawaited(_stream?.close());
    _retryWrite?.cancel();
    _writer.clear();
    _socket.close();
    onUnavailable?.call();
    onUnavailable = null;
  }
}

/// Keep the native server routes in reserve for one ICE generation. LiveKit
/// can put addresses in the initial SDP, send each later, or mix both forms.
/// Letting even one original UDP/TCP route through while the physical path is
/// starting makes the winner depend on the order of packets after rejoining.
class VoiceCandidateGate {
  VoiceCandidateGate({
    this.onFallback,
    required this.route,
    required this.open,
    required this.connected,
    required this.send,
    required this.apply,
  });

  final VoiceRoute route;
  final Future<VoiceDatagramPath> Function() open;
  final void Function()? onFallback;
  final bool Function() connected;
  final Future<void> Function(rtc.RTCIceCandidate) send;
  final Future<void> Function(rtc.RTCSessionDescription) apply;

  final _pending = <(String?, String?, int?), rtc.RTCIceCandidate>{};
  Future<VoiceDatagramPath?>? _opening;
  VoiceDatagramPath? _path;
  Timer? _deadline;
  bool _direct = false, _released = false, _ended = false;
  String? _ufrag;
  int _epoch = 0;

  Future<VoiceDatagramPath?> _open(int epoch) async {
    try {
      final path = await open();
      if (epoch != _epoch || _ended || _released) {
        path.close();
        return null;
      }
      path.onUnavailable = disconnected;
      return _path = path;
    } catch (e) {
      _reportRoute('fallback', failure: e);
      return null;
    }
  }

  void _hold(rtc.RTCIceCandidate item) {
    _pending[(item.candidate, item.sdpMid, item.sdpMLineIndex)] = item;
    if (!_direct && isGatewayCandidate(item.candidate ?? '', route)) {
      _direct = true;
      _deadline?.cancel();
      // Silent UDP starts the authenticated stream after 400 ms. Its
      // first dial can be retried. Native ICE remains available at 3.9 s.
      _deadline = Timer(const Duration(milliseconds: 3900), () {
        if (!connected()) disconnected();
      });
    } else if (!_direct) {
      // TCP can trickle first. Never strand a TCP-only server.
      _deadline ??= Timer(const Duration(milliseconds: 500), disconnected);
    }
  }

  void disconnected() {
    if (_ended || _released || _pending.isEmpty) return;
    _reportRoute('fallback');
    onFallback?.call();
    _released = true;
    _deadline?.cancel();
    final candidates = _pending.values.toList();
    _pending.clear();
    unawaited(_deliver(candidates, _epoch));
  }

  Future<void> _deliver(List<rtc.RTCIceCandidate> candidates, int epoch) async {
    for (final item in candidates) {
      if (_ended || epoch != _epoch) return;
      try {
        await send(item);
      } catch (_) {
        // One rejected address must not discard another usable fallback.
      }
    }
  }

  Future<void> addCandidate(rtc.RTCIceCandidate candidate) async {
    if (_ended) return;
    final text = candidate.candidate ?? '';
    if (!_released &&
        (_isGatewayTcp(text, route) || (text.isEmpty && _pending.isNotEmpty))) {
      _hold(candidate);
      return;
    }
    if (!_released && isGatewayCandidate(text, route)) {
      final epoch = _epoch;
      final path = await (_opening ??= _open(epoch));
      if (_ended || epoch != _epoch) return;
      if (!_released && path != null && !path.closed) {
        try {
          await send(
            rtc.RTCIceCandidate(
              path.alternate(text),
              candidate.sdpMid,
              candidate.sdpMLineIndex,
              usernameFragment: candidate.usernameFragment,
            ),
          );
          if (_ended || epoch != _epoch) return;
          if (!_released && !path.closed) {
            _hold(candidate);
            return;
          }
        } catch (_) {
          // Native ICE rejected the extra path. Use the original immediately.
        }
      }
      if (_ended || epoch != _epoch) return;
      disconnected();
    }
    await send(candidate);
  }

  Future<void> setRemoteDescription(
    rtc.RTCSessionDescription description,
  ) async {
    if (_ended) return;
    final sdp = description.sdp ?? '';
    final ufrag = RegExp(
      r'^a=ice-ufrag:(\S+)',
      multiLine: true,
    ).firstMatch(sdp)?.group(1);
    if (ufrag != null) {
      if (_ufrag != null && _ufrag != ufrag) _reset();
      _ufrag = ufrag;
    }
    if (_released || !sdp.contains('a=candidate:')) {
      return apply(description);
    }
    final epoch = _epoch;
    final newline = sdp.contains('\r\n') ? '\r\n' : '\n';
    final sections = sdp.split('${newline}m=');
    final originals = <rtc.RTCIceCandidate>[];
    for (var i = 1; i < sections.length; ++i) {
      final lines = sections[i].split(newline);
      final mid = RegExp(
        r'^a=mid:(\S+)',
        multiLine: true,
      ).firstMatch(sections[i])?.group(1);
      final kept = <String>[];
      final count = originals.length;
      for (final line in lines) {
        if (!line.startsWith('a=candidate:')) {
          kept.add(line);
          continue;
        }
        final text = line.substring(2);
        if (isGatewayCandidate(text, route)) {
          final path = await (_opening ??= _open(epoch));
          if (_ended || epoch != _epoch) return;
          if (_released || path == null || path.closed) {
            disconnected();
            return apply(description);
          }
          kept.add('a=${path.alternate(text)}');
        } else if (!_isGatewayTcp(text, route)) {
          kept.add(line);
          continue;
        }
        originals.add(rtc.RTCIceCandidate(text, mid, i - 1));
      }
      if (originals.length > count) {
        // This media section may still receive the real candidates later.
        kept.removeWhere((line) => line == 'a=end-of-candidates');
        sections[i] = kept.join(newline);
      }
    }
    if (originals.isEmpty) return apply(description);
    try {
      await apply(
        rtc.RTCSessionDescription(
          sections.join('${newline}m='),
          description.type,
        ),
      );
    } catch (_) {
      if (_ended || epoch != _epoch) return;
      disconnected();
      return apply(description);
    }
    if (_ended || epoch != _epoch) return;
    if (_released || (_path?.closed ?? false)) {
      await _deliver(originals, epoch);
    } else {
      originals.forEach(_hold);
    }
  }

  void _reset() {
    ++_epoch;
    _pending.clear();
    _deadline?.cancel();
    _deadline = null;
    _opening = null;
    _path?.close();
    _path = null;
    _direct = _released = false;
  }

  void close() {
    _ended = true;
    _reset();
  }
}

class _PhysicalPeer extends RTCPeerConnectionNative {
  _PhysicalPeer(super.id, super.configuration, this.route, this.connectStream,
      this.fallback, this.onStream, this.onRoute);
  final void Function(String?) onRoute;
  final void Function() fallback;
  final void Function()? onStream;
  final VoiceRoute route;
  final Future<WebSocket> Function() connectStream;
  late final _gate = VoiceCandidateGate(
    onFallback: () {
      onRoute('system');
      fallback();
    },
    route: route,
    open: () async {
      final path = await VoiceDatagramPath.open(route, connect: connectStream);
      path.onStream = onStream;
      path.onRoute = onRoute;
      return path;
    },
    connected: () =>
        iceConnectionState ==
            rtc.RTCIceConnectionState.RTCIceConnectionStateCompleted ||
        iceConnectionState ==
            rtc.RTCIceConnectionState.RTCIceConnectionStateConnected,
    send: super.addCandidate,
    apply: super.setRemoteDescription,
  );

  @override
  Future<void> addCandidate(rtc.RTCIceCandidate candidate) =>
      _gate.addCandidate(candidate);

  @override
  Future<void> setRemoteDescription(rtc.RTCSessionDescription description) =>
      _gate.setRemoteDescription(description);

  @override
  void eventListener(dynamic event) {
    final previous = iceConnectionState;
    super.eventListener(event);
    final current = iceConnectionState;
    if (current != previous &&
        (current ==
                rtc.RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
            current == rtc.RTCIceConnectionState.RTCIceConnectionStateFailed)) {
      _gate.disconnected();
    }
  }

  @override
  Future<void> dispose() {
    _gate.close();
    onRoute(null);
    return super.dispose();
  }

  @override
  Future<void> close() {
    _gate.close();
    onRoute(null);
    return super.close();
  }
}
