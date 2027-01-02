import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import '../platform/android_screen_share.dart';
import 'diagnostics.dart';
import 'models.dart';
import 'screen_share_capture.dart';
import 'screen_share_meter.dart';
import 'screen_share_flow.dart';
import 'screen_share_policy.dart';
import 'share_permission.dart';
import 'screen_share_sound.dart';

export 'screen_share_policy.dart'
    show ShareSettings, SharedDesktop, ShareWatchQuality;

/// One controller per adapter. All audio, video and viewer messages use
/// the room's existing transports, including both physical-route peers.
class ScreenShareController extends ChangeNotifier with WidgetsBindingObserver {
  static const watchTopic = 'tuomeng.share.watch.1';
  final _leases = ViewerLeases();
  final _clock = Stopwatch()..start();
  final _meter = ScreenShareMeter();
  final _flow = ScreenShareFlow();
  VoiceFirstBudget _budget = VoiceFirstBudget();
  String routeLabel = '正在检测';
  bool viaStream = false;
  String? _qualityErrorSid;
  ShareWatchQuality _watchQuality = ShareWatchQuality.auto;
  ShareWatchQuality get watchQuality => _watchQuality;
  bool get hasWatchLayers => _remote?.simulcasted ?? false;
  int get activeLayers => sharing ? _meter.activeLayers : 0;
  int? get videoSendWidth => sharing ? _meter.send?.width : null;
  int? get videoSendHeight => sharing ? _meter.send?.height : null;
  int? get videoSendFps => sharing ? _meter.send?.fps : null;
  int? get videoRecvWidth => watching ? _meter.recv?.width : null;
  int? get videoRecvHeight => watching ? _meter.recv?.height : null;
  int? get videoRecvFps => watching ? _meter.recv?.fps : null;

  Future<void> setWatchQuality(ShareWatchQuality quality) async {
    _watchQuality = quality;
    await _selectQuality();
    _notify();
  }

  Future<void> _selectQuality() async {
    final pub = _remote;
    if (pub == null || !_receiving || !pub.subscribed || !pub.simulcasted) {
      return;
    }
    final quality = _flow.quality(_watchQuality, _budget.state);
    try {
      await pub.setVideoQuality(quality);
      if (_qualityErrorSid == pub.sid) {
        _qualityErrorSid = null;
        _notify();
      }
    } catch (e) {
      if (_remote == pub) {
        _qualityErrorSid = pub.sid;
        _notify();
      }
      _report('failed', cause: e);
    }
  }

  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _listener;
  SharePermission? _grants;
  DesktopCapture? _capture;
  bool _disposed = false;
  bool _busy = false;
  bool _stopping = false;
  bool _deafened = false;
  bool _resuming = false;
  bool _background = false;
  int _lastReport = 0;
  Timer? _timer;
  Timer? _releaseGrants;
  String? _error;
  String? _watching;
  double _volume = 1;
  ShareSettings _settings = const ShareSettings();
  List<SharedDesktop> _streams = const [];

  List<SharedDesktop> get streams => _streams;
  String? get error => _error;
  String? get watchingId => _watching;
  bool get watching => _watching != null;
  bool get sharing => _capture?.sid != null;
  bool get sendingShareAudio => sharing && _capture?.audio != null;
  int? get videoSendKbps => sharing ? _meter.last['videoSendKbps'] : null;
  int? get videoRecvKbps => watching ? _meter.last['videoRecvKbps'] : null;
  bool get busy => _busy || _stopping;
  DisplayRoomFactory? audioRoomFactory;
  bool _playbackAllowed = false;
  String? _audioNotice;
  bool get hasAudioSupport =>
      supportsDesktopSound ||
      Platform.isAndroid &&
          _playbackAllowed &&
          audioRoomFactory != null &&
          supportsSeparateSound(_room?.localParticipant?.metadata);
  Future<void> _detectPlayback(lk.Room room) async {
    final allowed = await AndroidScreenShare.supportsAudio;
    if (_room != room || _disposed) return;
    _playbackAllowed = allowed;
    _notify();
  }

  bool get connected =>
      !_resuming && _room?.connectionState == lk.ConnectionState.connected;
  bool get canShare =>
      connected &&
      (_grants?.canShare ?? false) &&
      (Platform.isWindows || Platform.isAndroid || Platform.isLinux);
  int get viewers => _leases.count;
  ShareSettings get currentSettings => _settings;
  ShareSettings get _effective => _settings.forTransport(backup: viaStream);
  bool get backupLimited => viaStream && _effective.bitrateKbps < _settings.bitrateKbps;
  double get shareVolume => _volume;
  lk.VideoTrack? get preview => _capture?.video;
  bool get _networkPaused => _budget.state == VideoBudget.paused;
  bool get paused =>
      (sharing && viewers == 0) || ((sharing || watching) && _networkPaused);
  String? get watchStatus {
    if (!watching) return null;
    if (_networkPaused) return '网络拥堵，已暂停观看，优先保障语音';
    if (_background) return '已暂停观看';
    if (_watching == _qualityErrorSid) return '画质请求未送达，正在重试';
    if (_budget.state == VideoBudget.reduced ||
        _watchQuality == ShareWatchQuality.auto && _flow.limitWatcher) {
      return '网络波动，已降低观看画质';
    }
    return null;
  }

  String? get status {
    if (_networkPaused && (sharing || watching)) return '网络拥堵，已暂停画面，优先保障语音';
    if (sharing && viewers == 0) return '等待观看，暂不传输画面';
    if (sharing &&
        (_budget.state == VideoBudget.reduced || _flow.limitSender)) {
      return '网络波动，已降低共享画质';
    }

    if (sharing && viewers > 0 && _audioNotice != null) return _audioNotice;
    return sharing ? null : watchStatus;
  }

  lk.RemoteTrackPublication? get _remote {
    if (!watching) return null;
    for (final p
        in _room?.remoteParticipants.values ?? const <lk.RemoteParticipant>[]) {
      final pub = p.trackPublications[_watching];
      if (pub != null && pub.source == lk.TrackSource.screenShareVideo) {
        return pub;
      }
    }
    return null;
  }

  lk.RemoteTrackPublication? get _remoteSound {
    final peer = _remote?.participant;
    if (peer == null) return null;
    final regular = peer.audioTrackPublications
        .where((p) => p.source == lk.TrackSource.screenShareAudio)
        .firstOrNull;
    if (regular != null) return regular;
    final separate =
        _room?.remoteParticipants['${peer.identity}.display-audio'];
    if (separate == null ||
        !ownsSeparateSound(
          peer.identity,
          separate.identity,
          separate.metadata,
        )) {
      return null;
    }
    return separate.audioTrackPublications
        .where((p) => p.source == lk.TrackSource.screenShareAudio)
        .firstOrNull;
  }

  bool get hasRemoteAudio => _remoteSound != null;
  bool get _receiving =>
      watching && !_networkPaused && !_background && connected;
  lk.VideoTrack? get video {
    final track = _remote?.track;
    return _receiving && track is lk.RemoteVideoTrack ? track : null;
  }

  Set<String> audioIds() => <String>{
    ?_capture?.audio?.mediaStreamTrack.id,
    ?_remoteSound?.track?.mediaStreamTrack.id,
  };

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void clearError() {
    _error = null;
    _notify();
  }

  int get _videoLimit => paused
      ? 0
      : _flow.protectSender(_budget.plan(_effective, null, viewers)).bitrate ~/
            1000;

  void _report(String phase, {Object? cause}) {
    Diagnostics.event('share.state', {
      'phase': phase,
      'sharing': sharing,
      'watching': watching,
      if (sharing) ...{
        'viewers': viewers,
        'shareAudio': _capture?.audio != null,
        'videoLimitKbps': _videoLimit,
      },
      if (cause != null) 'code': Diagnostics.code(cause),
      if (sharing || watching) ..._meter.last,
    }, level: cause != null ? 'warn' : 'info');
  }

  /// Called only after successful room connection. Auto-subscribe is off:
  /// microphones must also be requested for people already present.
  void bind(lk.Room room) {
    _room = room;
    _grants = SharePermission(room);
    _budget = VoiceFirstBudget();
    _flow.resetViewer();
    _flow.resetSender();
    viaStream = false;
    _background = _resuming = false;
    _meter.clear();
    _error = null;
    _volume = 1;
    if (Platform.isAndroid) {
      WidgetsBinding.instance.addObserver(this);
      unawaited(_detectPlayback(room));
    }
    void change({bool grants = false}) {
      if (!identical(room, _room)) return;
      _refresh(sync: grants);
    }

    _listener = room.createListener()
      ..on<lk.ParticipantConnectedEvent>((_) => change(grants: true))
      ..on<lk.ParticipantDisconnectedEvent>((_) => change(grants: true))
      ..on<lk.ParticipantMetadataUpdatedEvent>((_) => change(grants: true))
      ..on<lk.ParticipantPermissionsUpdatedEvent>((_) => change(grants: true))
      ..on<lk.TrackPublishedEvent>((_) => change())
      ..on<lk.TrackUnpublishedEvent>((_) => change())
      ..on<lk.TrackSubscriptionPermissionChangedEvent>((_) => change())
      ..on<lk.TrackSubscribedEvent>((event) {
        if (!identical(room, _room)) return;
        if (event.publication.sid == _watching) unawaited(_selectQuality());
        if (event.publication.source == lk.TrackSource.screenShareAudio) {
          unawaited(_applySound(event.publication));
          Future<void>.delayed(const Duration(milliseconds: 100), () async {
            if (identical(room, _room)) await _applySound(event.publication);
          });
        }
        if (event.publication.source != lk.TrackSource.microphone) change();
      })
      ..on<lk.TrackUnsubscribedEvent>((_) => change())
      ..on<lk.LocalTrackPublishedEvent>((_) => change(grants: true))
      ..on<lk.LocalTrackUnpublishedEvent>((event) {
        if (!identical(room, _room)) return;
        if (_capture?.sid == event.publication.sid) unawaited(stop());
        change(grants: true);
      })
      ..on<lk.DataReceivedEvent>((event) {
        if (identical(room, _room)) _ack(event);
      })
      ..on<lk.RoomReconnectingEvent>((_) {
        if (!identical(room, _room)) return;
        _resuming = true;
        // A full negotiation must never restart screen capture without a
        // fresh choice, especially after an Android projection was revoked.
        unawaited(stop());
        _notify();
      })
      ..on<lk.RoomResumingEvent>((_) {
        if (!identical(room, _room)) return;
        _resuming = true;
        _leases.clear();
        _updateSender();
        _notify();
      })
      ..on<lk.RoomReconnectedEvent>((_) {
        if (!identical(room, _room)) return;
        _resuming = false;
        change(grants: true);
        _updateSender(force: true);
        _pulse();
      })
      ..on<lk.RoomDisconnectedEvent>((_) {
        if (!identical(room, _room)) return;
        _resuming = true;
        unawaited(stop());
        _notify();
      });
    _timer = Timer.periodic(const Duration(seconds: 4), (_) => _pulse());
    _refresh();
  }

  void _pulse() {
    final room = _room;
    if (room == null || !connected) return;
    if (_leases.prune(
      _clock.elapsedMilliseconds,
      room.remoteParticipants.keys,
    )) {
      _updateSender();
      _notify();
    }
    if (_receiving) {
      _sendWatch(_remote, true);
      unawaited(_selectQuality());
    }
    if (sharing) unawaited(_capture?.checkWindow());
    // Also recovers a lost subscribe request after a permission change.
    _subscribe();
  }

  void _refresh({bool sync = false}) {
    final room = _room;
    if (room == null) return;
    if (sync && (_capture != null || _releaseGrants != null)) {
      if (_capture != null && !(_grants?.canShare ?? false)) {
        unawaited(stop());
      } else {
        try {
          _grants?.sync(true);
          _capture?.playback?.sync();
        } catch (e) {
          _report('failed', cause: e);
          unawaited(stop());
        }
      }
    }
    if (_leases.prune(
      _clock.elapsedMilliseconds,
      room.remoteParticipants.keys,
    )) {
      _updateSender();
    }
    _streams = List.unmodifiable([
      for (final peer in room.remoteParticipants.values)
        if (_grants?.canReceiveFrom(peer) ?? false)
          for (final p in peer.videoTrackPublications)
            if (p.source == lk.TrackSource.screenShareVideo)
              SharedDesktop(
                id: p.sid,
                identity: peer.identity,
                name: peer.name,
              ),
    ]);
    if (watching &&
        room.localParticipant?.permissions.canPublishData == false) {
      _watching = null;
      _error = '当前频道限制发送观看请求，已停止观看。';
    }
    if (watching && !_streams.any((s) => s.id == _watching)) {
      _sendWatch(_remote, false);
      _watching = null;
      _report('stopped');
    }
    _subscribe();
    _notify();
  }

  void _subscribe() {
    final room = _room;
    if (room == null ||
        !connected ||
        room.localParticipant?.permissions.canSubscribe != true) {
      return;
    }
    final sound = _audible && _remote?.subscribed == true ? _remoteSound : null;
    for (final peer in room.remoteParticipants.values.toList()) {
      for (final pub in peer.trackPublications.values.toList()) {
        final want = wantsTrack(
          source: pub.source,
          kind: pub.kind,
          watch: _receiving && pub.sid == _watching,
          listen: identical(sound, pub),
        );
        if (want == pub.subscribed || !pub.subscriptionAllowed) continue;
        unawaited(_request(pub, want));
      }
    }
  }

  static bool wantsTrack({
    required lk.TrackSource source,
    required lk.TrackType kind,
    required bool watch,
    required bool listen,
  }) => switch (source) {
    lk.TrackSource.microphone ||
    lk.TrackSource.unknown => kind == lk.TrackType.AUDIO,
    lk.TrackSource.screenShareVideo => watch && kind == lk.TrackType.VIDEO,
    lk.TrackSource.screenShareAudio => listen && kind == lk.TrackType.AUDIO,
    _ => false,
  };

  Future<void> _request(lk.RemoteTrackPublication pub, bool want) async {
    try {
      if (want) {
        await pub.subscribe();
      } else {
        await pub.unsubscribe();
      }
    } catch (e) {
      _report('failed', cause: e);
    }
  }

  Future<void> _sendWatch(lk.RemoteTrackPublication? pub, bool active) async {
    final local = _room?.localParticipant;
    if (pub == null || local == null || !connected) return;
    try {
      await local.publishData(
        // Advertise an ordinary subscription to 0.4.2 too. Its old "2"
        // message reduced every other viewer's resolution on a shared uplink.
        [active ? 1 : 0, ...pub.sid.codeUnits],
        topic: watchTopic,
        reliable: true,
        destinationIdentities: [pub.participant.identity],
      );
    } catch (e) {
      _report('failed', cause: e);
    }
  }

  void _ack(lk.DataReceivedEvent event) {
    final sid = _capture?.sid;
    final from = event.participant;
    if (sid == null ||
        event.topic != watchTopic ||
        from == null ||
        event.data.length != sid.length + 1 ||
        event.data.first > 2 ||
        !identical(from, _room?.remoteParticipants[from.identity]) ||
        String.fromCharCodes(event.data.skip(1)) != sid) {
      return;
    }
    final prior = viewers;
    _leases.mark(
      from.identity,
      _clock.elapsedMilliseconds,
      watching: event.data.first != 0,
    );
    if (viewers != prior) {
      _updateSender();
      _report('changed');
      _notify();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) unawaited(stop());
    final hidden = switch (state) {
      AppLifecycleState.resumed => false,
      AppLifecycleState.inactive => _background,
      _ => true,
    };
    if (_background == hidden) return;
    _background = hidden;
    // Only pause viewing. A user-initiated Android projection must continue
    // under the system's foreground indicator when switching to the game.
    if (watching) {
      _sendWatch(_remote, _receiving);
      _subscribe();
      _notify();
    }
  }

  Future<void> watch(String id) async {
    if (!connected || !streams.any((s) => s.id == id)) return;
    if (_room?.localParticipant?.permissions.canPublishData != true) {
      _error = '当前频道限制发送观看请求，请联系管理员。';
      _notify();
      return;
    }
    if (_watching != id) {
      _sendWatch(_remote, false);
      _meter.clear();
      _flow.resetViewer();
    }
    _error = null;
    _qualityErrorSid = null;
    _watching = id;
    _subscribe();
    _notify();
    _sendWatch(_remote, _receiving);
    _report('start');
  }

  Future<void> stopWatching() async {
    if (!watching) return;
    _sendWatch(_remote, false);
    _watching = null;
    _meter.clear();
    _subscribe();
    _report('stopped');
    _notify();
  }

  bool get _audible => _receiving && !_deafened && _volume > 0;
  Future<void> _applySound(lk.RemoteTrackPublication? pub) async {
    final track = pub?.track;
    if (track is! lk.RemoteAudioTrack || track.isDisposed) return;
    final media = track.mediaStreamTrack;
    final target = (_audible && identical(pub, _remoteSound)) ? _volume : 0.0;
    if (target == 0) media.enabled = false;
    try {
      await rtc.Helper.setVolume(target, media);
      if (target > 0 &&
          _audible &&
          identical(pub, _remoteSound) &&
          !track.isDisposed &&
          !media.enabled) {
        media.enabled = true;
      }
    } catch (e) {
      _report('failed', cause: e);
    }
  }

  Future<void> setShareVolume(double volume) async {
    if (!volume.isFinite) return;
    _volume = volume.clamp(0.0, 2.0);
    final sound = _applySound(_remoteSound);
    _subscribe();
    _notify();
    await sound;
  }

  void setDeafened(bool deafened) {
    if (_deafened == deafened) return;
    _deafened = deafened;
    if (watching) {
      unawaited(_applySound(_remoteSound));
      _subscribe();
    }
  }

  Future<void> start(
    ShareSettings settings, {
    String? sourceId,
    bool window = false,
  }) async {
    if (busy || _capture != null) return;
    final room = _room;
    _error = null;
    if (room == null || !canShare) {
      _error = '暂时不能共享，请检查频道权限和连接。';
      _notify();
      return;
    }
    _settings = settings.bounded(allowAudio: hasAudioSupport);
    _releaseGrants?.cancel();
    _releaseGrants = null;
    late final DesktopCapture capture;
    capture = DesktopCapture(room, _effective, () {
      if (_capture == capture) unawaited(stop());
    });
    _audioNotice = null;
    capture.audioRoomFactory = audioRoomFactory;
    capture.mayHearPlayback = (identity) =>
        !paused && _leases.contains(identity);
    capture.onAudioStatus = (value) {
      if (_capture != capture) return;
      _audioNotice = switch (value) {
        'silent' => '暂未收到应用声音，部分应用禁止录制',
        'failed' => '应用声音已停止，画面和语音不受影响',
        _ => null,
      };
      _notify();
    };
    _flow.resetSender();
    _capture = capture;
    _busy = true;
    _leases.clear();
    _meter.clear();
    _notify();
    bool opened = false;
    try {
      opened = await capture.open(
        sourceId,
        window: window,
        beforePublish: () {
          if (_capture != capture || !canShare) {
            throw StateError('No longer allowed');
          }
          _grants!.sync(true);
        },
      );
      if (_capture != capture) return;
      if (!opened) {
        _error = '屏幕共享已取消，请重新选择要分享的画面。';
      } else {
        if (_settings.audio && capture.audio == null) {
          _error = '画面已共享，系统无法提供共享声音。';
        }
        _report('start');
      }
    } catch (e) {
      if (_capture == capture) {
        _error = Platform.isAndroid
            ? _settings.audio
                  ? '共享未启动，请在前台授权录屏和播放采集，或关闭声音后只分享画面。'
                  : '共享未启动，请在前台重新授权屏幕录制。当前语音仍可使用。'
            : '共享未启动，请检查窗口是否仍打开，或关掉共享声音后重试。';
        if (e is PlatformException && _settings.audio) {
          if (e.code == 'playback_permission') {
            _error = '安卓共享设备声音需要系统录音权限。只分享画面时，请先关闭共享设备声音。';
          } else if (e.code == 'playback_unsupported') {
            _error = '这台设备暂不支持共享声音，请关闭共享设备声音后只分享画面。';
          }
        }
        _report('failed', cause: e);
      }
    } finally {
      if (!opened || _capture != capture) {
        if (_capture == capture) _capture = null;
        await capture.close();
        if (_room == room && _capture == null) _restorePermissions();
      }
      _busy = false;
      _updateSender();
      _notify();
    }
  }

  void _restorePermissions() {
    // LiveKit signals an unpublish before the remote peer's old track has
    // drained. Avoid briefly exposing that track to auto-subscribing clients.
    _releaseGrants?.cancel();
    _releaseGrants = Timer(const Duration(seconds: 2), () {
      _releaseGrants = null;
      if (_capture != null) return;
      try {
        _grants?.sync(false);
      } catch (e) {
        _report('failed', cause: e);
      }
    });
  }

  Future<void> stop() async {
    final capture = _capture;
    if (capture == null) return;
    _stopping = true;
    _capture = null;
    _leases.clear();
    _meter.clear();
    _notify();
    try {
      await capture.close();
    } finally {
      _stopping = false;
      if (identical(_room, capture.room)) {
        if (!_busy) _restorePermissions();
        _report('stopped');
      }
      _notify();
    }
  }

  void _updateSender({bool force = false}) {
    final cap = _capture;
    if (cap == null || !sharing || busy) return;
    cap.playback?.sync();
    final plan = _budget.plan(_effective, _meter.source ?? cap.source, viewers);
    unawaited(cap.update(_flow.protectSender(plan), force: force));
  }

  void restrictStream() {
    if (viaStream) return;
    viaStream = true;
    _updateSender();
    _notify();
  }

  void network(NetworkMetricsSnapshot sample) {
    if (!_budget.sample(sample) || (!sharing && !watching)) return;
    _updateSender();
    if (watching) {
      _sendWatch(_remote, _receiving);
      _subscribe();
    }
    unawaited(_selectQuality());
    _report(_networkPaused ? 'paused' : 'changed');
    _notify();
  }

  void stats(List<List<rtc.StatsReport>> reports) {
    if (!connected || (!sharing && !watching)) return;
    _meter.read(reports, sending: sharing, receiving: _receiving);
    if (_flow.sample(
      reports,
      sending: sharing && viewers > 0,
      receiving: _receiving,
    )) {
      unawaited(_selectQuality());
    }
    // Some desktop builds omit source dimensions. If the native picker
    // also could not resolve them, use the first encoded dimensions to
    // calibrate subsequent frames, never scale a scaled frame a second time.
    final cap = _capture;
    final width = _meter.last['videoWidth'],
        height = _meter.last['videoHeight'];
    if (cap != null &&
        viewers > 0 &&
        cap.source == null &&
        _meter.source == null &&
        width != null &&
        width > 0 &&
        height != null &&
        height > 0) {
      cap.source = (width, height);
    }
    _updateSender();
    _notify();
    final time = _clock.elapsedMilliseconds;
    if (time - _lastReport >= 10000) {
      _lastReport = time;
      _report('changed');
    }
  }

  Future<void> detach() async {
    if (_room == null) return;
    if (Platform.isAndroid) WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    _releaseGrants?.cancel();
    _releaseGrants = null;
    final listener = _listener;
    _listener = null;
    _watching = null;
    _streams = const [];
    _room = null;
    _grants?.dispose();
    _grants = null;
    final release = stop();
    _notify();
    await listener?.dispose();
    await release;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(detach());
    super.dispose();
  }
}
