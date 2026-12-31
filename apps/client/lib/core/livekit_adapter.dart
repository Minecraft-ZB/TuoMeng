import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'android_call_audio.dart';
import 'diagnostics.dart';
import 'direct_voice.dart';
import 'livekit_microphone.dart';
import 'microphone_flow.dart';
import 'local_voice_activity.dart';
import 'models.dart';
import 'rtc_network_metrics.dart';

/// LiveKit 远端成员快照（来自 SFU 实时状态）。
class LiveKitRemoteParticipantSnapshot {
  const LiveKitRemoteParticipantSnapshot({
    required this.identity,
    required this.name,
    required this.isMuted,
    required this.isSpeaking,
  });

  final String identity;
  final String name;
  final bool isMuted;
  final bool isSpeaking;
}

/// LiveKit 断开事件描述。
class LiveKitDisconnectInfo {
  const LiveKitDisconnectInfo({
    this.reasonName,
    this.isKicked = false,
    this.isRoomDeleted = false,
  });

  final String? reasonName;
  final bool isKicked;
  final bool isRoomDeleted;
}

/// LiveKit 房间数据通道接收事件。
class LiveKitDataMessage {
  const LiveKitDataMessage({
    required this.topic,
    required this.data,
    required this.senderIdentity,
  });

  final String? topic;
  final List<int> data;
  final String senderIdentity;
}

/// LiveKit 客户端适配抽象（生产环境走 [RealLiveKitAdapter]，自动化测试可注入桩实现）。
abstract class LiveKitAdapter {
  Stream<Set<String>> get activeSpeakersStream;
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream;
  Stream<LiveKitDataMessage> get dataMessagesStream;
  Stream<NetworkMetricsSnapshot> get networkMetricsStream;
  Stream<bool> get localHostMutedStream;
  Stream<RoomConnectionPhase> get connectionPhaseStream;
  Stream<LiveKitDisconnectInfo> get disconnectedStream;

  Future<void> connect({
    required String url,
    required String token,
    required AudioProcessingSettings audioProcessing,
    required bool initialMicEnabled,
    String? inputDeviceId,
    String? outputDeviceId,
  });

  Future<void> setMicrophoneEnabled(
    bool enabled, {
    required AudioProcessingSettings audioProcessing,
    String? inputDeviceId,
    bool forceRestartTrack = false,
  });

  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  });

  Future<void> publishData({
    required String topic,
    required List<int> payload,
    bool reliable = true,
  });

  Future<void> disconnect();

  Future<void> dispose();
}

abstract interface class VoiceQualityControls {
  Future<void> setVoiceQuality(VoiceQuality quality);
}

abstract interface class MicrophoneHealthSource {
  Stream<MicRecoveryRequest> get microphoneRecoveryStream;
}

/// 基于官方 `livekit_client` + `flutter_webrtc` 的真实语音房间适配器。
class RealLiveKitAdapter
    implements LiveKitAdapter, VoiceQualityControls, MicrophoneHealthSource {
  final _flow = MicrophoneFlow();
  final _recovery = StreamController<MicRecoveryRequest>.broadcast(sync: true);
  @override
  Stream<MicRecoveryRequest> get microphoneRecoveryStream => _recovery.stream;
  Timer? _healthTimer;
  int _generation = 0;
  int _monitorGeneration = 0;
  bool _checking = false;
  int _misses = 0;
  bool _reported = false;

  bool _current(lk.Room room) =>
      identical(room, _room) && !_intentionalDisconnect;

  final _localAudioChanged = StreamController<void>.broadcast();
  Stream<void> get localAudioChanged => _localAudioChanged.stream;

  // Voice publishing and data publishing have independent permissions.
  bool get canShareLatency {
    final room = _room;
    return room != null &&
        _current(room) &&
        room.connectionState == lk.ConnectionState.connected &&
        room.localParticipant?.permissions.canPublishData == true;
  }

  bool get isMicrophoneLive {
    final room = _room;
    final local = room?.localParticipant;
    if (room == null || local == null || !_canPublish(room, local)) {
      return false;
    }
    final track = local
        .getTrackPublicationBySource(lk.TrackSource.microphone)
        ?.track;
    return track != null &&
        track.isActive &&
        !track.muted &&
        track.mediaStreamTrack.enabled &&
        track.sender != null;
  }

  /// Read only the already-published local sender. A switched input or a
  /// queued mute invalidates the sample even if the SDK returns it later.
  Future<double?> localMicrophoneLevel() async {
    final room = _room;
    if (room == null || !isMicrophoneLive) return null;
    final local = room.localParticipant!;
    final track = local
        .getTrackPublicationBySource(lk.TrackSource.microphone)
        ?.track;
    final sender = track?.sender;
    final trackId = track?.mediaStreamTrack.id;
    if (sender == null || trackId == null) return null;
    final reports = await sender.getStats();
    final current = local
        .getTrackPublicationBySource(lk.TrackSource.microphone)
        ?.track;
    if (!_current(room) ||
        !isMicrophoneLive ||
        !identical(current?.sender, sender) ||
        current?.mediaStreamTrack.id != trackId) {
      return null;
    }
    return microphoneLevel(reports, trackId);
  }

  bool _canPublish(lk.Room room, lk.LocalParticipant local) {
    if (!_current(room) ||
        !identical(local, room.localParticipant) ||
        room.connectionState != lk.ConnectionState.connected) {
      return false;
    }
    final permissions = local.permissions;
    return permissions.canPublish &&
        (permissions.canPublishSources.isEmpty ||
            permissions.canPublishSources.any(
              (source) => source.name == 'MICROPHONE',
            ));
  }

  Future<void> _checkMicrophone(lk.Room room) async {
    final mic = _microphone;
    if (!_current(room) || _checking || _healthTimer == null || mic == null) {
      return;
    }
    final generation = _monitorGeneration;
    _checking = true;
    try {
      final failed = await mic.needsRecovery().timeout(
        const Duration(seconds: 2),
      );
      if (generation != _monitorGeneration ||
          !identical(mic, _microphone) ||
          !_canPublish(room, mic.participant)) {
        return;
      }
      if (failed != true) {
        _misses = 0;
        if (failed == false) _reported = false;
      } else if (++_misses >= 2 && !_reported && !_recovery.isClosed) {
        _reported = true;
        Diagnostics.event('audio.issue', {
          'reason': 'microphone',
          'phase': 'stalled',
          'missing': _misses,
        }, level: 'warn');
        _recovery.add(const MicRecoveryRequest.detached());
      }
    } catch (e) {
      if (generation == _monitorGeneration) {
        Diagnostics.event('audio.issue', {
          'reason': 'probe',
          'code': Diagnostics.code(e),
        }, level: 'warn');
      }
      // A native read failure alone is not evidence that a track has stopped.
      if (generation == _monitorGeneration) _misses = 0;
    } finally {
      if (generation == _monitorGeneration) _checking = false;
    }
  }

  final StreamController<Set<String>> _activeSpeakersController =
      StreamController<Set<String>>.broadcast();
  final StreamController<List<LiveKitRemoteParticipantSnapshot>>
  _remoteParticipantsController =
      StreamController<List<LiveKitRemoteParticipantSnapshot>>.broadcast();
  final StreamController<LiveKitDataMessage> _dataMessagesController =
      StreamController<LiveKitDataMessage>.broadcast();
  final StreamController<NetworkMetricsSnapshot> _networkMetricsController =
      StreamController<NetworkMetricsSnapshot>.broadcast();
  final StreamController<bool> _localHostMutedController =
      StreamController<bool>.broadcast();
  final StreamController<RoomConnectionPhase> _connectionPhaseController =
      StreamController<RoomConnectionPhase>.broadcast();
  final StreamController<LiveKitDisconnectInfo> _disconnectedController =
      StreamController<LiveKitDisconnectInfo>.broadcast();

  lk.Room? _room;
  LiveKitMicrophone? _microphone;
  VoiceQuality _quality = VoiceQuality.standard;

  @override
  Future<void> setVoiceQuality(VoiceQuality quality) async {
    await _microphone?.setVoiceQuality(quality);
    _quality = quality;
  }

  lk.EventsListener<lk.RoomEvent>? _roomListener;
  RtcNetworkMonitor? _monitor;

  Map<String, double> _lastVolumes = <String, double>{};
  bool _lastDeafened = false;
  bool _intentionalDisconnect = false;

  @override
  Stream<Set<String>> get activeSpeakersStream =>
      _activeSpeakersController.stream;

  @override
  Stream<List<LiveKitRemoteParticipantSnapshot>> get remoteParticipantsStream =>
      _remoteParticipantsController.stream;

  @override
  Stream<LiveKitDataMessage> get dataMessagesStream =>
      _dataMessagesController.stream;

  @override
  Stream<NetworkMetricsSnapshot> get networkMetricsStream =>
      _networkMetricsController.stream;

  @override
  Stream<bool> get localHostMutedStream => _localHostMutedController.stream;

  @override
  Stream<RoomConnectionPhase> get connectionPhaseStream =>
      _connectionPhaseController.stream;

  @override
  Stream<LiveKitDisconnectInfo> get disconnectedStream =>
      _disconnectedController.stream;

  lk.AudioCaptureOptions _buildCaptureOptions(
    AudioProcessingSettings audioProcessing,
    String? inputDeviceId,
  ) {
    return lk.AudioCaptureOptions(
      deviceId: (inputDeviceId != null && inputDeviceId.isNotEmpty)
          ? inputDeviceId
          : null,
      echoCancellation: audioProcessing.echoCancellation,
      noiseSuppression: audioProcessing.noiseSuppression,
      autoGainControl: audioProcessing.autoGainControl,
      stopAudioCaptureOnMute: false,
    );
  }

  @override
  Future<void> connect({
    required String url,
    required String token,
    required AudioProcessingSettings audioProcessing,
    required bool initialMicEnabled,
    String? inputDeviceId,
    String? outputDeviceId,
  }) async {
    final generation = ++_generation;
    await _disconnectRoom();
    if (_generation != generation) return;
    await prepareAndroidCallAudio();
    if (_generation != generation) return;
    _intentionalDisconnect = false;
    _connectionPhaseController.add(RoomConnectionPhase.connecting);

    final captureOptions = _buildCaptureOptions(audioProcessing, inputDeviceId);
    final room = await createVoiceRoom(
      url,
      token,
      lk.RoomOptions(
        defaultAudioCaptureOptions: captureOptions,
        defaultAudioPublishOptions: microphonePublishOptions(_quality),
        defaultAudioOutputOptions: lk.AudioOutputOptions(
          deviceId: (outputDeviceId != null && outputDeviceId.isNotEmpty)
              ? outputDeviceId
              : null,
        ),
        adaptiveStream: false,
        dynacast: false,
      ),
    );
    if (_generation != generation) {
      await room.dispose();
      return;
    }
    _room = room;

    final listener = room.createListener();
    _roomListener = listener;
    _bindRoomEvents(listener, room);

    final clock = Stopwatch()..start();
    Diagnostics.event('voice.transport', {'phase': 'connecting'});
    try {
      await room.connect(url, token);
      if (!_current(room)) return;
      Diagnostics.event('voice.transport', {
        'phase': 'connected',
        'durationMs': clock.elapsedMilliseconds,
      });
      _connectionPhaseController.add(RoomConnectionPhase.connected);

      await setMicrophoneEnabled(
        initialMicEnabled,
        audioProcessing: audioProcessing,
        inputDeviceId: inputDeviceId,
      );
      if (!_current(room)) return;
      _startMonitoring(room);
      _emitRemoteParticipantsSnapshot(room);
      await _applyRemoteTrackVolumes(room);
    } catch (e) {
      Diagnostics.event('voice.transport', {
        'phase': 'failed',
        'durationMs': clock.elapsedMilliseconds,
        'code': Diagnostics.code(e),
      }, level: 'error');
      if (_current(room)) await disconnect();
      rethrow;
    }
  }

  void _bindRoomEvents(lk.EventsListener<lk.RoomEvent> listener, lk.Room room) {
    void reconnecting() {
      if (!_current(room)) return;
      Diagnostics.event('voice.transport', {
        'phase': 'reconnecting',
      }, level: 'warn');
      _stopMonitoring();
      _networkMetricsController.add(const NetworkMetricsSnapshot());
      if (!_connectionPhaseController.isClosed) {
        _connectionPhaseController.add(RoomConnectionPhase.reconnecting);
      }
    }

    listener
      ..on<lk.ActiveSpeakersChangedEvent>((event) {
        if (!_current(room)) return;
        final speakingIds = event.speakers.map((p) => p.identity).toSet();
        if (!_activeSpeakersController.isClosed) {
          _activeSpeakersController.add(speakingIds);
        }
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.ParticipantConnectedEvent>((_) {
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.ParticipantDisconnectedEvent>((_) {
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.TrackMutedEvent>((event) {
        if (!_current(room)) return;
        if (event.participant == room.localParticipant) {
          _localAudioChanged.add(null);
          _flow.reset();
          _monitor?.resetSender();
        }
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.TrackUnmutedEvent>((event) {
        if (!_current(room)) return;
        if (event.participant == room.localParticipant) {
          _localAudioChanged.add(null);
          _flow.reset();
          _monitor?.resetSender();
        }
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.LocalTrackPublishedEvent>((_) {
        if (!_current(room)) return;
        _localAudioChanged.add(null);
        _flow.reset();
        _monitor?.resetSender();
      })
      ..on<lk.LocalTrackUnpublishedEvent>((event) {
        if (!_current(room) ||
            event.publication.source != lk.TrackSource.microphone) {
          return;
        }
        _localAudioChanged.add(null);
        _flow.reset();
        _monitor?.resetSender();
        unawaited(_checkMicrophone(room));
      })
      ..on<lk.TrackSubscribedEvent>((event) {
        if (!_current(room)) return;
        final track = event.track;
        if (track is lk.RemoteAudioTrack) {
          unawaited(
            applySingleRemoteTrackVolume(event.participant.identity, track),
          );
        }
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.TrackUnsubscribedEvent>((_) {
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.ParticipantPermissionsUpdatedEvent>((event) {
        if (!_current(room)) return;
        if (event.participant == room.localParticipant) {
          final canPublish = event.permissions.canPublish;
          _localAudioChanged.add(null);
          if (!_localHostMutedController.isClosed) {
            _localHostMutedController.add(!canPublish);
          }
        }
      })
      ..on<lk.DataReceivedEvent>((event) {
        if (!_current(room)) return;
        if (!_dataMessagesController.isClosed) {
          _dataMessagesController.add(
            LiveKitDataMessage(
              topic: event.topic,
              data: event.data,
              senderIdentity:
                  event.participant?.identity ?? event.participantIdentity,
            ),
          );
        }
      })
      ..on<lk.RoomResumingEvent>((_) => reconnecting())
      ..on<lk.RoomReconnectingEvent>((_) => reconnecting())
      ..on<lk.RoomReconnectedEvent>((_) {
        if (!identical(room, _room) || _intentionalDisconnect) return;
        Diagnostics.event('voice.transport', {'phase': 'restored'});
        _startMonitoring(room);
        if (!_connectionPhaseController.isClosed) {
          _connectionPhaseController.add(RoomConnectionPhase.connected);
        }
        _emitRemoteParticipantsSnapshot(room);
        unawaited(_applyRemoteTrackVolumes(room));
      })
      ..on<lk.RoomDisconnectedEvent>((event) {
        if (!identical(room, _room) || _intentionalDisconnect) return;
        Diagnostics.event('voice.transport', {
          'phase': 'disconnected',
          'reason': event.reason?.name ?? 'unknown',
        }, level: 'warn');
        _stopMonitoring();
        _networkMetricsController.add(const NetworkMetricsSnapshot());
        if (!_connectionPhaseController.isClosed) {
          _connectionPhaseController.add(RoomConnectionPhase.disconnected);
        }
        if (!_disconnectedController.isClosed) {
          _disconnectedController.add(
            LiveKitDisconnectInfo(
              reasonName: event.reason?.name,
              isKicked: event.reason == lk.DisconnectReason.participantRemoved,
              isRoomDeleted: event.reason == lk.DisconnectReason.roomDeleted,
            ),
          );
        }
      });
  }

  void _observeSender(lk.Room room, List<rtc.StatsReport> reports, int? pulse) {
    if (!_current(room)) return;
    final mic = _microphone;
    final track = room.localParticipant
        ?.getTrackPublicationBySource(lk.TrackSource.microphone)
        ?.track;
    final id = track?.mediaStreamTrack.id;
    if (mic == null ||
        track is! lk.LocalAudioTrack ||
        id == null ||
        !isMicrophoneLive) {
      _flow.reset();
      return;
    }
    final issue = _flow.observe(
      reports,
      trackId: id,
      hasPeers: room.remoteParticipants.isNotEmpty,
      pulse: pulse,
    );
    if (issue == null || _recovery.isClosed) return;
    final revision = _flow.generation;
    Diagnostics.event('audio.issue', {
      'reason': issue.name,
      'phase': 'stalled',
      'stalled': true,
      'durationMs': _flow.stalledMs,
      'count': room.remoteParticipants.length,
    }, level: 'error');
    _recovery.add(
      MicRecoveryRequest.frozen(
        issue,
        () =>
            _current(room) &&
            room.remoteParticipants.isNotEmpty &&
            _flow.generation == revision &&
            _flow.reported &&
            identical(_microphone, mic) &&
            track.mediaStreamTrack.id == id &&
            isMicrophoneLive &&
            mic.prepareRepublish(track),
      ),
    );
  }

  void _startMonitoring(lk.Room room) {
    if (!identical(room, _room) || _intentionalDisconnect) return;
    _stopMonitoring();
    _healthTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_checkMicrophone(room));
    });
    _monitor = RtcNetworkMonitor(
      // LiveKit 2.16 exposes the selected ICE pair only via engine transports.
      // Poll the connection even when the user hasn't published a microphone.
      connections: () => [
        // ignore: invalid_use_of_internal_member
        room.engine.primary?.pc,
        // ignore: invalid_use_of_internal_member
        room.engine.publisher?.pc,
        // ignore: invalid_use_of_internal_member
        room.engine.subscriber?.pc,
      ].whereType<rtc.RTCPeerConnection>(),
      // ignore: invalid_use_of_internal_member
      publisher: () => room.engine.publisher?.pc,
      onPublisherStats: (stats, pulse) => _observeSender(room, stats, pulse),
      microphoneEnabled: () =>
          room.localParticipant?.isMicrophoneEnabled() ?? false,
      onSample: (metrics) {
        if (identical(room, _room) && !_networkMetricsController.isClosed) {
          _networkMetricsController.add(metrics);
        }
      },
    )..start();
  }

  void _stopMonitoring() {
    _flow.reset();
    ++_monitorGeneration;
    _healthTimer?.cancel();
    _healthTimer = null;
    _misses = 0;
    _checking = false;
    _reported = false;
    _monitor?.stop();
    _monitor = null;
  }

  void _emitRemoteParticipantsSnapshot(lk.Room room) {
    if (!_current(room) || _remoteParticipantsController.isClosed) {
      return;
    }
    final snapshots = room.remoteParticipants.values
        .map((participant) {
          final muted = !participant.isMicrophoneEnabled();
          return LiveKitRemoteParticipantSnapshot(
            identity: participant.identity,
            name: participant.name.isNotEmpty
                ? participant.name
                : participant.identity,
            isMuted: muted,
            isSpeaking: participant.isSpeaking,
          );
        })
        .toList(growable: false);
    _remoteParticipantsController.add(snapshots);
  }

  @visibleForTesting
  Future<void> applySingleRemoteTrackVolume(
    String participantIdentity,
    lk.RemoteAudioTrack track,
  ) async {
    // This is a remote WebRTC track gain, not a system volume fraction.
    final targetVolume = _lastDeafened
        ? 0.0
        : RoomMemberView.listeningVolume(
            _lastVolumes[participantIdentity] ?? 1.0,
          );
    try {
      await rtc.Helper.setVolume(targetVolume, track.mediaStreamTrack);
    } catch (_) {
      // 个别平台音轨释放瞬间可能抛异常，静默忽略防止中断通话。
    }
  }

  Future<void> _applyRemoteTrackVolumes(
    lk.Room room, {
    Map<String, double>? previous,
  }) async {
    for (final participant in room.remoteParticipants.values) {
      if (!_current(room)) return;
      final id = participant.identity;
      if (previous != null && previous[id] == _lastVolumes[id]) continue;
      for (final pub in participant.audioTrackPublications) {
        final track = pub.track;
        if (track is lk.RemoteAudioTrack) {
          await applySingleRemoteTrackVolume(participant.identity, track);
        }
      }
    }
  }

  @override
  Future<void> setMicrophoneEnabled(
    bool enabled, {
    required AudioProcessingSettings audioProcessing,
    String? inputDeviceId,
    bool forceRestartTrack = false,
  }) async {
    final room = _room;
    final local = room?.localParticipant;
    if (room == null || local == null) return;
    if (!identical(_microphone?.participant, local)) {
      _microphone?.close();
      _microphone = LiveKitMicrophone(
        local,
        quality: _quality,
        canEnable: () => _canPublish(room, local),
      );
    }
    try {
      if (!enabled || forceRestartTrack) {
        _flow.reset();
        _monitor?.resetSender();
      }
      await _microphone!.apply(
        enabled,
        _buildCaptureOptions(audioProcessing, inputDeviceId),
        forceRestart: forceRestartTrack,
      );
    } catch (e) {
      Diagnostics.event('audio.issue', {
        'phase': 'failed',
        'reason': 'microphone',
        'muted': !enabled,
        'code': Diagnostics.code(e),
      }, level: 'error');
      rethrow;
    }
  }

  @override
  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  }) async {
    // Dragging one slider should not queue native calls for every other track.
    final previous = deafened == _lastDeafened ? _lastVolumes : null;
    _lastVolumes = Map<String, double>.from(participantVolumes);
    _lastDeafened = deafened;
    final room = _room;
    if (room == null) {
      return;
    }
    await _applyRemoteTrackVolumes(room, previous: previous);
  }

  @override
  Future<void> publishData({
    required String topic,
    required List<int> payload,
    bool reliable = true,
  }) async {
    final local = _room?.localParticipant;
    if (local == null) {
      return;
    }
    await local.publishData(payload, reliable: reliable, topic: topic);
  }

  @override
  Future<void> disconnect() {
    ++_generation;
    return _disconnectRoom();
  }

  Future<void> _disconnectRoom() async {
    _intentionalDisconnect = true;
    _microphone?.close();
    _microphone = null;
    _stopMonitoring();
    final listener = _roomListener;
    _roomListener = null;
    final room = _room;
    _room = null;
    await listener?.dispose();
    if (room != null) {
      try {
        await room.disconnect();
      } catch (e) {
        Diagnostics.event('voice.transport', {
          'phase': 'failed',
          'reason': 'leave',
          'code': Diagnostics.code(e),
        }, level: 'warn');
      }
      try {
        await room.dispose();
      } catch (_) {}
    }
  }

  @override
  Future<void> dispose() async {
    await disconnect();
    await _recovery.close();
    await _localAudioChanged.close();
    await _activeSpeakersController.close();
    await _remoteParticipantsController.close();
    await _dataMessagesController.close();
    await _networkMetricsController.close();
    await _localHostMutedController.close();
    await _connectionPhaseController.close();
    await _disconnectedController.close();
  }
}
