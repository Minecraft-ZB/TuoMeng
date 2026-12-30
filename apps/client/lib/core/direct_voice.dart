import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
// Native peer construction mirrors flutter_webrtc 1.8.0. Keep this boundary
// isolated until it exposes an interface preference on Windows.
// ignore: implementation_imports
import 'package:flutter_webrtc/src/native/rtc_peerconnection_impl.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
// ignore: implementation_imports
import 'package:livekit_client/src/core/engine.dart';

import 'direct_network.dart';

Future<lk.Room> createVoiceRoom(
  String url,
  String token,
  lk.RoomOptions options,
) async {
  final route = await directNetwork.forVoice(url);
  if (route == null) return lk.Room(roomOptions: options);
  // ignore: invalid_use_of_internal_member
  final engine = Engine(
    roomOptions: options,
    connectOptions: const lk.ConnectOptions(),
    peerConnectionCreate: (config, [constraints = const {}]) async {
      if (!directNetwork.enabled.value) {
        return rtc.createPeerConnection(config, constraints);
      }
      final response = await rtc.WebRTC.invokeMethod('createPeerConnection', {
        'configuration': config,
        'constraints': constraints.isNotEmpty
            ? constraints
            : {
                'mandatory': <String, dynamic>{},
                'optional': [
                  {'DtlsSrtpKeyAgreement': true},
                ],
              },
      });
      return _PhysicalPeer(
        response['peerConnectionId'] as String,
        config,
        route,
        () => connectVoiceStream(directNetwork.endpoint!, route, token),
      );
    },
  );
  return lk.Room(roomOptions: options, engine: engine);
}

const _voicePort = 7882;

/// Only this installation's public LiveKit UDP host candidate qualifies.
/// Leave all other candidates, including TCP and TURN, to ordinary WebRTC.
bool isGatewayCandidate(String candidate, VoiceRoute route) {
  final p = candidate.trim().split(RegExp(r'\s+'));
  return p.length >= 8 &&
      p[0].startsWith('candidate:') &&
      p[1] == '1' &&
      p[2].toLowerCase() == 'udp' &&
      int.tryParse(p[3]) != null &&
      p[4] == route.gateway.address &&
      p[5] == '$_voicePort' &&
      p[6] == 'typ' &&
      p[7] == 'host';
}

/// An extra ICE path, per peer, with one local WebRTC socket and one fixed
/// server endpoint. No packet inspection, persistent state or shared listener.
/// The original WebRTC stack authenticates ICE and encrypts/decrypts media.
class VoiceDatagramPath {
  VoiceDatagramPath._(this._socket, this.route, this._connect) {
    _socket.writeEventsEnabled = false;
    _socket.listen(_handle, onError: (Object _) => close());
  }
  final VoiceRoute route;
  final RawDatagramSocket _socket;
  final Future<WebSocket> Function()? _connect;
  Timer? _compatibility;
  WebSocket? _stream;
  bool _udpConfirmed = false;
  int? _peerPort;
  bool _closed = false;
  int get port => _socket.port;
  bool get closed => _closed;

  static Future<VoiceDatagramPath> open(
    VoiceRoute route, {
    Future<WebSocket> Function()? connect,
  }) async {
    final socket = await RawDatagramSocket.bind(
      route.local,
      0,
      reuseAddress: false,
    );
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

  // A physical interface can reach HTTPS while real-time UDP is unavailable.
  // Only try the service's secure compatibility stream after UDP is silent.
  Future<void> _tryStream() async {
    if (_closed || _udpConfirmed || _connect == null) return;
    try {
      final stream = await _connect();
      if (_closed || _udpConfirmed) {
        unawaited(stream.close());
        return;
      }
      _stream = stream;
      stream.listen(
        (data) {
          if (!_closed &&
              data is List<int> &&
              data.isNotEmpty &&
              data.length <= 8192) {
            try {
              _socket.send(data, route.local, _peerPort!);
            } on SocketException {
              close();
            }
          }
        },
        onError: (Object _) => close(),
        onDone: close,
      );
    } catch (_) {
      // Native WebRTC still has the service's original candidates.
    }
  }

  void _handle(RawSocketEvent event) {
    if (event != RawSocketEvent.read || _closed) return;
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
            } else {
              _compatibility ??= Timer(
                const Duration(milliseconds: 145),
                _tryStream,
              );
              _socket.send(data.data, route.gateway, _voicePort);
            }
          }
        } else if (data.address == route.gateway &&
            data.port == _voicePort &&
            _peerPort != null &&
            _stream == null) {
          _udpConfirmed = true;
          _compatibility?.cancel();
          _socket.send(data.data, route.local, _peerPort!);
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
    _socket.close();
  }
}

class _PhysicalPeer extends RTCPeerConnectionNative {
  _PhysicalPeer(super.id, super.configuration, this.route, this.connectStream);
  final VoiceRoute route;
  final Future<WebSocket> Function() connectStream;
  Future<VoiceDatagramPath?>? _opening;
  VoiceDatagramPath? _path;
  bool _ended = false;
  final _fallbacks = <Timer>{};

  Future<VoiceDatagramPath?> _open() async {
    try {
      final path = await VoiceDatagramPath.open(route, connect: connectStream);
      if (_ended) {
        path.close();
        return null;
      }
      return _path = path;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> addCandidate(rtc.RTCIceCandidate candidate) async {
    final text = candidate.candidate ?? '';
    if (!_ended && isGatewayCandidate(text, route)) {
      final path = await (_opening ??= _open());
      if (_ended) return;
      if (path != null && !path.closed) {
        try {
          await super.addCandidate(
            rtc.RTCIceCandidate(
              path.alternate(text),
              candidate.sdpMid,
              candidate.sdpMLineIndex,
            ),
          );
          if (_ended) return;
          // Keep the SDK's normal route available for handoff / UDP failure.
          late final Timer timer;
          timer = Timer(const Duration(milliseconds: 1100), () async {
            _fallbacks.remove(timer);
            if (!_ended) {
              try {
                await super.addCandidate(candidate);
              } catch (_) {
                /* stale ICE generation */
              }
            }
          });
          _fallbacks.add(timer);
          return;
        } catch (_) {
          /* Native ICE rejected the extra path. */
        }
      }
    }
    if (!_ended) await super.addCandidate(candidate);
  }

  @override
  Future<void> setRemoteDescription(
    rtc.RTCSessionDescription description,
  ) async {
    final sdp = description.sdp ?? '';
    final lines = sdp.split('\r\n');
    if (lines.any(
      (s) =>
          s.startsWith('a=candidate:') &&
          isGatewayCandidate(s.substring(2), route),
    )) {
      final path = await (_opening ??= _open());
      if (path != null && !path.closed && !_ended) {
        final withExtra = <String>[];
        for (final s in lines) {
          if (s.startsWith('a=candidate:') &&
              isGatewayCandidate(s.substring(2), route)) {
            withExtra.add('a=${path.alternate(s.substring(2))}');
          }
          withExtra.add(s);
        }
        try {
          await super.setRemoteDescription(
            rtc.RTCSessionDescription(withExtra.join('\r\n'), description.type),
          );
          return;
        } catch (_) {
          /* Fall back to the unmodified session. */
        }
      }
    }
    await super.setRemoteDescription(description);
  }

  void _end() {
    _ended = true;
    for (final timer in _fallbacks) {
      timer.cancel();
    }
    _fallbacks.clear();
    _path?.close();
  }

  @override
  Future<void> dispose() {
    _end();
    return super.dispose();
  }

  @override
  Future<void> close() {
    _end();
    return super.close();
  }
}
