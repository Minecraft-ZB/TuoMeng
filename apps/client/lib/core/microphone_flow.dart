import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

/// Counts WebRTC capture callbacks, including perfectly silent frames. Never
/// opens an input or stores sound. Other platforms provide media-source stats.
Future<int?> capturePulse() async {
  if (!Platform.isWindows) return null;
  try {
    return await const MethodChannel('tuomeng/windows_audio')
        .invokeMethod<int>('microphoneCapturePulse')
        .timeout(const Duration(milliseconds: 200));
  } catch (_) {
    return null;
  }
}

enum MicFlowIssue { capture, sender, noPackets }

class MicRecoveryRequest {
  const MicRecoveryRequest.detached() : issue = null, confirm = null;
  const MicRecoveryRequest.frozen(this.issue, this.confirm);

  final MicFlowIssue? issue;
  // Called synchronously just before actually applying a repair. It rejects
  // stale evidence after a device refresh, a mute, or a spontaneous recovery.
  final bool Function()? confirm;
}

double? _valid(Object? value) {
  final n = double.tryParse('$value');
  return n != null && n.isFinite && n >= 0 ? n : null;
}

typedef _Observation = ({
  String stream,
  double at,
  double bytes,
  double? packets,
  double? duration,
  double? energy,
  double? level,
  int? pulse,
});

_Observation? _outbound(
  List<rtc.StatsReport> reports,
  String trackId,
  int? pulse,
) {
  final byId = {for (final r in reports) r.id: r.values};
  _Observation? selected;
  for (final r in reports) {
    if (r.type != 'outbound-rtp') continue;
    final v = r.values;
    if (v['active'] == false || v['isRemote'] == true) continue;
    final source = byId[v['mediaSourceId']];
    final kind = v['kind'] ?? v['mediaType'] ?? source?['kind'];
    if (kind != 'audio' &&
        !(kind == null &&
            byId[v['codecId']]?['mimeType']?.toString().startsWith('audio/') ==
                true)) {
      continue;
    }
    final track = source?['trackIdentifier'] ?? v['trackIdentifier'];
    if (track != null && track != trackId) continue;
    final bytes = _valid(v['bytesSent']);
    if (bytes == null || !r.timestamp.isFinite || r.timestamp < 0) continue;
    if (selected != null) return null; // ambiguous old/new senders
    selected = (
      stream: '$trackId/${r.id}/${v['ssrc']}',
      at: r.timestamp,
      bytes: bytes,
      packets: _valid(v['packetsSent']),
      duration: _valid(source?['totalSamplesDuration']),
      energy: _valid(source?['totalAudioEnergy']),
      level: _valid(source?['audioLevel']),
      pulse: pulse != null && pulse >= 0 ? pulse : null,
    );
  }
  return selected;
}

/// Detect an enabled publication that stopped *transporting* audio. This is
/// independent from diagnostics, the UI speaking light, and the SDK's flags.
class MicrophoneFlow {
  _Observation? _last;
  int _intervals = 0;
  int _evidence = 0;
  int _frozen = 0;
  double _us = 0;
  bool _sent = false;
  bool _peerReturned = false;
  bool _alone = false;
  bool _hadFrames = false;
  bool _hadSamples = false;
  int _generation = 0;
  bool _reported = false;

  int get generation => _generation;
  bool get reported => _reported;
  int get stalledMs => (_us / 1000).round();

  void _clear() {
    _generation++;
    _intervals = _evidence = _frozen = 0;
    _us = 0;
    _reported = false;
  }

  void reset() {
    _clear();
    _last = null;
    _sent = _alone = _peerReturned = _hadFrames = _hadSamples = false;
  }

  MicFlowIssue? observe(
    List<rtc.StatsReport> reports, {
    required String trackId,
    required bool hasPeers,
    int? pulse,
  }) {
    final next = _outbound(reports, trackId, pulse);
    if (next == null) {
      reset();
      return null;
    }
    final last = _last;
    if (last == null ||
        next.stream != last.stream ||
        next.at <= last.at ||
        next.at - last.at > 2500000 ||
        next.bytes < last.bytes ||
        (next.packets != null &&
            last.packets != null &&
            next.packets! < last.packets!) ||
        (next.duration != null &&
            last.duration != null &&
            next.duration! < last.duration!)) {
      reset();
      _last = next;
      _alone = !hasPeers;
      return null;
    }
    _last = next;
    final frames = next.pulse != null && last.pulse != null
        ? (next.pulse! & 0xffffffff) != (last.pulse! & 0xffffffff)
        : null;
    final voiced = frames == true && next.pulse! >> 32 != last.pulse! >> 32;
    final samples = next.duration != null && last.duration != null
        ? next.duration! > last.duration!
        : null;
    if (frames == true || ((next.pulse ?? 0) & 0xffffffff) != 0) {
      _hadFrames = true;
    }
    if (samples == true || (next.duration ?? 0) > 0) _hadSamples = true;
    if (_alone && hasPeers) _peerReturned = true;
    _alone = !hasPeers;
    final packets = next.packets != null && last.packets != null;
    if (next.bytes > last.bytes || packets && next.packets! > last.packets!) {
      _sent = true;
      _peerReturned = false;
      _clear();
      return null;
    }
    // No listeners, no repair. A pause while alone must never cycle devices.
    if (!hasPeers) {
      _clear();
      return null;
    }
    final dt = next.at - last.at;
    _intervals++;
    _us += dt;
    // Absence of statistics is NOT evidence of capture failure. Require a
    // nonzero or previously advancing capture clock before declaring a stall.
    final stopped =
        (_hadFrames && frames == false) ||
        (_hadSamples && samples == false && frames != true);
    _frozen = stopped ? _frozen + 1 : 0;
    final energy = next.energy != null && last.energy != null
        ? (next.energy! - last.energy!) / (dt / 1000000)
        : null;
    if (voiced || (next.level ?? 0) >= 0.014 || (energy ?? 0) >= 0.000196) {
      _evidence++;
    }
    if (_reported || _intervals < 4 || _us < 3750000) return null;
    // Missing media-source fields on older runtimes: only use the precise
    // peer-return signature, after a prior healthy stream and six frozen
    // packet/byte intervals. A live, quiet source alone is never a failure.
    final reason = _frozen >= 3
        ? MicFlowIssue.capture
        : _evidence >= 2
        ? MicFlowIssue.sender
        : _sent &&
              _peerReturned &&
              _intervals >= 6 &&
              _us >= 5750000 &&
              packets &&
              samples == null &&
              frames != true
        ? MicFlowIssue.noPackets
        : null;
    if (reason != null) _reported = true;
    return reason;
  }
}
