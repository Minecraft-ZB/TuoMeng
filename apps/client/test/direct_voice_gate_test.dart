import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:tuomeng/core/direct_network.dart';
import 'package:tuomeng/core/direct_voice.dart';

const _udp = 'candidate:1 1 udp 2113994751 203.0.113.9 7882 typ host';
const _tcp =
    'candidate:2 1 TCP 16714300 203.0.113.9 7881 typ host tcptype passive';
const _other = 'candidate:3 1 udp 16600000 203.0.113.3 3478 typ relay';
final VoiceRoute _route = (
  local: InternetAddress.loopbackIPv4,
  index: 1,
  gateway: InternetAddress('203.0.113.9'),
);
rtc.RTCIceCandidate _candidate(String text) =>
    rtc.RTCIceCandidate(text, 'audio', 0, usernameFragment: 'one');
rtc.RTCSessionDescription _description(
  String generation,
  List<String> addresses, {
  String eol = '\r\n',
}) => rtc.RTCSessionDescription(
  [
    'v=0',
    'm=audio 9 UDP/TLS/RTP/SAVPF 111',
    'a=ice-ufrag:$generation',
    'a=mid:audio',
    for (final address in addresses) 'a=$address',
    'a=end-of-candidates',
    'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
    'a=mid:data',
    'a=$_other',
    'a=end-of-candidates',
    '',
  ].join(eol),
  'offer',
);

class _Path extends Fake implements VoiceDatagramPath {
  @override
  bool closed = false;
  @override
  void Function()? onUnavailable;
  @override
  String alternate(String original) => 'candidate:tm$_udp';
  @override
  void close() {
    if (closed) return;
    closed = true;
    onUnavailable?.call();
  }
}

class _Join {
  final sent = <rtc.RTCIceCandidate>[];
  final applied = <String>[];
  var connected = false;
  var failOpen = false;
  var rejectDirect = false;
  final paths = <_Path>[];
  Completer<void>? block;
  late final gate = VoiceCandidateGate(
    route: _route,
    open: () async {
      if (failOpen) throw const SocketException('no interface');
      if (block != null) await block!.future;
      final path = _Path();
      paths.add(path);
      return path;
    },
    connected: () => connected,
    send: (candidate) async {
      if (rejectDirect && candidate.candidate!.startsWith('candidate:tm')) {
        throw StateError('native transport rejected direct');
      }
      sent.add(candidate);
    },
    apply: (sdp) async {
      if (rejectDirect && sdp.sdp!.contains('candidate:tm')) {
        throw StateError('native transport rejected direct');
      }
      applied.add(sdp.sdp!);
    },
  );
  List<String?> get addresses => sent.map((c) => c.candidate).toList();
}

void main() {
  test('burst sends retry when writable in both directions, without duplicates', () {
    var busy = true, armed = 0;
    final delivered = <(int, bool)>[];
    final writer = VoiceDatagramWriter((data, gateway) {
      if (busy) return 0;
      delivered.add((data.first, gateway));
      return data.length;
    }, () => armed++, now: () => 0);
    writer.send([1], upstream: true);
    writer.send([2], upstream: false);
    expect(armed, 1);
    writer.writable();
    expect(armed, 2);
    busy = false;
    writer.writable();
    writer.writable();
    writer.send([3], upstream: true);
    expect(delivered, [(1,true), (2,false), (3,true)]);
    expect(writer.pending, 0);
  });

  test('stale bursts cannot delay new speech or leak into another call', () {
    var ms = 0;
    final delivered = <int>[];
    final writer = VoiceDatagramWriter((data, gateway) {
      if (ms < 60) return 0;
      delivered.add(data.first);
      return data.length;
    }, () {}, now: () => ms);
    for (var i = 0; i < 180; i++) {
      writer.send([i], upstream: true);
    }
    expect(writer.pending, 96);
    ms = 61;
    writer.send([222], upstream: false);
    writer.writable();
    expect(delivered, [222]);
    ms = 0;
    writer.send([1], upstream: true);
    writer.clear();
    ms = 1;
    writer.writable();
    expect(writer.pending, 0);
  });

  test('route reports both directions and clears retired peers', () {
    final labels = <String>[];
    final report = VoicePathLabels(labels.add);
    report.set('send', 'pending');
    expect(labels.last, '正在检测');
    report.set('send', 'udp');
    report.set('recv', 'websocket');
    expect(labels.last, 'UDP 直连 / HTTPS 直连（备用）');
    report.set('send', null);
    expect(labels.last, 'HTTPS 直连（备用）');
    report.set('recv', 'system');
    expect(labels.last, '系统线路');
    report.set('recv', null);
    expect(labels.last, '正在检测');
  });

  testWidgets(
    'TCP first, then UDP: keep a healthy direct call off the system route',
    (tester) async {
      final call = _Join();
      await call.gate.addCandidate(_candidate(_tcp));
      await tester.pump(const Duration(milliseconds: 100));
      expect(call.sent, isEmpty);
      await call.gate.addCandidate(_candidate(_udp));
      await tester.pump(const Duration(milliseconds: 2400));
      expect(call.addresses, ['candidate:tm$_udp']);
      expect(call.sent.single.usernameFragment, 'one');
      call.connected = true;
      await tester.pump(const Duration(seconds: 5));
      await call.gate.addCandidate(_candidate(_tcp));
      await call.gate.addCandidate(_candidate(''));
      await call.gate.addCandidate(_candidate(_other));
      expect(call.addresses, ['candidate:tm$_udp', _other]);
      // A later connection loss must release both originals exactly once.
      call.gate.disconnected();
      call.gate.disconnected();
      await tester.pump();
      expect(call.addresses, ['candidate:tm$_udp', _other, _tcp, _udp, '']);
      call.gate.close();
    },
  );

  testWidgets(
    'full SDP isolates both routes, preserving unrelated media and MID',
    (tester) async {
      for (final eol in ['\r\n', '\n']) {
        final call = _Join();
        final offer = _description('one', [_udp, _tcp], eol: eol);
        await call.gate.setRemoteDescription(offer);
        expect(call.applied.single, contains('a=candidate:tm$_udp'));
        expect(call.applied.single, isNot(contains('a=$_udp')));
        expect(call.applied.single, isNot(contains(_tcp)));
        expect(
          call.applied.single,
          contains('a=$_other${eol}a=end-of-candidates'),
        );
        expect(call.sent, isEmpty);
        await tester.pump(const Duration(seconds: 4));
        expect(call.addresses, [_udp, _tcp]);
        expect(
          call.sent.every((c) => c.sdpMid == 'audio' && c.sdpMLineIndex == 0),
          isTrue,
        );
        call.gate.close();
      }
    },
  );

  testWidgets(
    'an exit and rejoin cancels old callbacks including a late bind',
    (tester) async {
      final old = _Join()..block = Completer<void>();
      await old.gate.addCandidate(_candidate(_tcp));
      final pending = old.gate.addCandidate(_candidate(_udp));
      old.gate.close();
      final current = _Join()..connected = true;
      await current.gate.addCandidate(_candidate(_udp));
      old.block!.complete();
      await pending;
      await tester.pump(const Duration(seconds: 5));
      expect(old.paths.single.closed, isTrue);
      expect(old.sent, isEmpty);
      expect(current.addresses, ['candidate:tm$_udp']);
      current.paths.single.close();
      await tester.pump();
      expect(current.addresses, ['candidate:tm$_udp', _udp]);
      current.gate.close();
    },
  );

  testWidgets(
    'an ICE restart forgets the old path and its fallback addresses',
    (tester) async {
      final call = _Join();
      await call.gate.setRemoteDescription(_description('one', [_udp, _tcp]));
      await call.gate.setRemoteDescription(_description('two', [_udp]));
      expect(call.paths.first.closed, isTrue);
      expect(call.paths.last.closed, isFalse);
      await tester.pump(const Duration(seconds: 4));
      expect(call.addresses, [_udp]);
      call.gate.close();
    },
  );

  testWidgets('no direct route cannot strand TCP-only or rejected candidates', (
    tester,
  ) async {
    final tcp = _Join();
    await tcp.gate.addCandidate(_candidate(_tcp));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tcp.addresses, [_tcp]);
    tcp.gate.close();
    for (final reject in [true, false]) {
      final call = _Join()
        ..rejectDirect = reject
        ..failOpen = !reject;
      await call.gate.addCandidate(_candidate(_udp));
      expect(call.addresses, [_udp]);
      call.gate.close();
      final other = _Join()
        ..rejectDirect = reject
        ..failOpen = !reject;
      final offer = _description('one', [_tcp, _udp]);
      await other.gate.setRemoteDescription(offer);
      expect(other.applied.single, offer.sdp);
      other.gate.close();
    }
  });
}
