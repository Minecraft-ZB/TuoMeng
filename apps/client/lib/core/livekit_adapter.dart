import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'livekit_microphone.dart';
import 'models.dart';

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

/// 基于官方 `livekit_client` + `flutter_webrtc` 的真实语音房间适配器。
class RealLiveKitAdapter implements LiveKitAdapter {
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
  lk.EventsListener<lk.RoomEvent>? _roomListener;
  final Map<String, lk.EventsListener<lk.TrackEvent>> _trackListeners =
      <String, lk.EventsListener<lk.TrackEvent>>{};

  Map<String, double> _lastVolumes = <String, double>{};
  bool _lastDeafened = false;
  NetworkMetricsSnapshot _latestMetrics = const NetworkMetricsSnapshot();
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
    await disconnect();
    _intentionalDisconnect = false;
    _latestMetrics = const NetworkMetricsSnapshot();
    _connectionPhaseController.add(RoomConnectionPhase.connecting);

    final captureOptions = _buildCaptureOptions(audioProcessing, inputDeviceId);
    final room = lk.Room(
      roomOptions: lk.RoomOptions(
        defaultAudioCaptureOptions: captureOptions,
        defaultAudioPublishOptions: const lk.AudioPublishOptions(
          dtx: true,
          red: true,
        ),
        defaultAudioOutputOptions: lk.AudioOutputOptions(
          deviceId: (outputDeviceId != null && outputDeviceId.isNotEmpty)
              ? outputDeviceId
              : null,
        ),
        adaptiveStream: false,
        dynacast: false,
      ),
    );
    _room = room;

    final listener = room.createListener();
    _roomListener = listener;
    _bindRoomEvents(listener, room);

    try {
      await room.connect(url, token);
      _connectionPhaseController.add(RoomConnectionPhase.connected);

      await setMicrophoneEnabled(
        initialMicEnabled,
        audioProcessing: audioProcessing,
        inputDeviceId: inputDeviceId,
      );
      _attachLocalAudioTrackStatsListener(room);
      _emitRemoteParticipantsSnapshot(room);
      await _reapplyAllRemoteTrackVolumes(room);
    } catch (e) {
      await disconnect();
      rethrow;
    }
  }

  void _bindRoomEvents(
    lk.EventsListener<lk.RoomEvent> listener,
    lk.Room room,
  ) {
    listener
      ..on<lk.ActiveSpeakersChangedEvent>((event) {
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
      ..on<lk.TrackMutedEvent>((_) {
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.TrackUnmutedEvent>((_) {
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.LocalTrackPublishedEvent>((_) {
        _attachLocalAudioTrackStatsListener(room);
      })
      ..on<lk.TrackSubscribedEvent>((event) {
        final track = event.track;
        if (track is lk.RemoteAudioTrack) {
          _attachRemoteAudioTrackStatsListener(track);
          unawaited(
            _applySingleRemoteTrackVolume(
              event.participant.identity,
              track,
            ),
          );
        }
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.TrackUnsubscribedEvent>((event) {
        _disposeTrackListener(event.track.sid ?? event.track.getCid());
        _emitRemoteParticipantsSnapshot(room);
      })
      ..on<lk.ParticipantPermissionsUpdatedEvent>((event) {
        if (event.participant == room.localParticipant) {
          final canPublish = event.permissions.canPublish;
          if (!_localHostMutedController.isClosed) {
            _localHostMutedController.add(!canPublish);
          }
        }
      })
      ..on<lk.DataReceivedEvent>((event) {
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
      ..on<lk.RoomReconnectingEvent>((_) {
        if (!_connectionPhaseController.isClosed) {
          _connectionPhaseController.add(RoomConnectionPhase.reconnecting);
        }
      })
      ..on<lk.RoomReconnectedEvent>((_) {
        if (!_connectionPhaseController.isClosed) {
          _connectionPhaseController.add(RoomConnectionPhase.connected);
        }
        _emitRemoteParticipantsSnapshot(room);
        unawaited(_reapplyAllRemoteTrackVolumes(room));
      })
      ..on<lk.RoomDisconnectedEvent>((event) {
        if (_intentionalDisconnect) {
          return;
        }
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

  void _attachLocalAudioTrackStatsListener(lk.Room room) {
    final local = room.localParticipant;
    if (local == null) {
      return;
    }
    for (final pub in local.audioTrackPublications) {
      final track = pub.track;
      if (track is lk.LocalAudioTrack) {
        final key = 'local_${track.sid ?? track.getCid()}';
        if (_trackListeners.containsKey(key)) {
          continue;
        }
        final listener = track.createListener();
        listener.on<lk.AudioSenderStatsEvent>((event) {
          final rttSec = event.stats.roundTripTime;
          final sent = (event.stats.packetsSent ?? 0).toDouble();
          final lost = (event.stats.packetsLost ?? 0).toDouble();
          final total = sent + lost;
          final lossPct = total > 0 ? (lost / total * 100.0).clamp(0.0, 100.0) : 0.0;
          final jitterMs = event.stats.jitter != null
              ? event.stats.jitter!.toDouble() * 1000.0
              : null;
          _latestMetrics = _latestMetrics.copyWith(
            rttMs: rttSec != null ? rttSec.toDouble() * 1000.0 : _latestMetrics.rttMs,
            packetLossPercent: lossPct,
            jitterMs: jitterMs ?? _latestMetrics.jitterMs,
            updatedAt: DateTime.now(),
          );
          if (!_networkMetricsController.isClosed) {
            _networkMetricsController.add(_latestMetrics);
          }
        });
        _trackListeners[key] = listener;
      }
    }
  }

  void _attachRemoteAudioTrackStatsListener(lk.RemoteAudioTrack track) {
    final key = track.sid ?? track.getCid();
    if (_trackListeners.containsKey(key)) {
      return;
    }
    final listener = track.createListener();
    listener.on<lk.AudioReceiverStatsEvent>((event) {
      final received = (event.stats.packetsReceived ?? 0).toDouble();
      final lost = (event.stats.packetsLost ?? 0).toDouble();
      final total = received + lost;
      final lossPct = total > 0 ? (lost / total * 100.0).clamp(0.0, 100.0) : 0.0;
      final jitterMs = event.stats.jitter != null
          ? event.stats.jitter!.toDouble() * 1000.0
          : null;
      _latestMetrics = _latestMetrics.copyWith(
        packetLossPercent: lossPct,
        jitterMs: jitterMs ?? _latestMetrics.jitterMs,
        updatedAt: DateTime.now(),
      );
      if (!_networkMetricsController.isClosed) {
        _networkMetricsController.add(_latestMetrics);
      }
    });
    _trackListeners[key] = listener;
  }

  void _disposeTrackListener(String key) {
    final existing = _trackListeners.remove(key);
    if (existing != null) {
      unawaited(existing.dispose());
    }
  }

  void _emitRemoteParticipantsSnapshot(lk.Room room) {
    if (_remoteParticipantsController.isClosed) {
      return;
    }
    final snapshots = room.remoteParticipants.values.map((participant) {
      final muted = !participant.isMicrophoneEnabled();
      return LiveKitRemoteParticipantSnapshot(
        identity: participant.identity,
        name: participant.name.isNotEmpty ? participant.name : participant.identity,
        isMuted: muted,
        isSpeaking: participant.isSpeaking,
      );
    }).toList(growable: false);
    _remoteParticipantsController.add(snapshots);
  }

  Future<void> _applySingleRemoteTrackVolume(
    String participantIdentity,
    lk.RemoteAudioTrack track,
  ) async {
    // 受 flutter_webrtc 原生接口跨端差异限制，此处明确将单人音量限定在 0.0~1.0（0%~100%）。
    final targetVolume = _lastDeafened
        ? 0.0
        : (_lastVolumes[participantIdentity] ?? 1.0).clamp(0.0, 1.0);
    try {
      await rtc.Helper.setVolume(targetVolume, track.mediaStreamTrack);
    } catch (_) {
      // 个别平台音轨释放瞬间可能抛异常，静默忽略防止中断通话。
    }
  }

  Future<void> _reapplyAllRemoteTrackVolumes(lk.Room room) async {
    for (final participant in room.remoteParticipants.values) {
      for (final pub in participant.audioTrackPublications) {
        final track = pub.track;
        if (track is lk.RemoteAudioTrack) {
          await _applySingleRemoteTrackVolume(participant.identity, track);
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
      _microphone = LiveKitMicrophone(local);
    }
    await _microphone!.apply(
      enabled,
      _buildCaptureOptions(audioProcessing, inputDeviceId),
      forceRestart: forceRestartTrack,
    );
    if (enabled && identical(_room, room)) {
      _attachLocalAudioTrackStatsListener(room);
    }
  }

  @override
  Future<void> applyRemoteVolumes({
    required Map<String, double> participantVolumes,
    required bool deafened,
  }) async {
    _lastVolumes = Map<String, double>.from(participantVolumes);
    _lastDeafened = deafened;
    final room = _room;
    if (room == null) {
      return;
    }
    await _reapplyAllRemoteTrackVolumes(room);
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
    await local.publishData(
      payload,
      reliable: reliable,
      topic: topic,
    );
  }

  @override
  Future<void> disconnect() async {
    _intentionalDisconnect = true;
    _microphone?.close();
    _microphone = null;
    for (final listener in _trackListeners.values) {
      await listener.dispose();
    }
    _trackListeners.clear();
    await _roomListener?.dispose();
    _roomListener = null;
    final room = _room;
    _room = null;
    if (room != null) {
      try {
        await room.disconnect();
      } catch (_) {}
      try {
        await room.dispose();
      } catch (_) {}
    }
  }

  @override
  Future<void> dispose() async {
    await disconnect();
    await _activeSpeakersController.close();
    await _remoteParticipantsController.close();
    await _dataMessagesController.close();
    await _networkMetricsController.close();
    await _localHostMutedController.close();
    await _connectionPhaseController.close();
    await _disconnectedController.close();
  }
}
