import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'capture_diagnostics.dart';
import 'diagnostics.dart';
import 'direct_network.dart';
import 'models.dart';
import 'room_controller.dart';
import 'update_service.dart';

void captureAppErrors() {
  final previousFlutter = FlutterError.onError;
  FlutterError.onError = (details) {
    Diagnostics.event('app.error', {
      'category': 'flutter',
      'code': Diagnostics.code(details.exception),
    }, level: 'error');
    previousFlutter?.call(details);
  };
  final dispatcher = WidgetsBinding.instance.platformDispatcher;
  final previous = dispatcher.onError;
  dispatcher.onError = (error, stack) {
    Diagnostics.event('app.error', {
      'category': 'platform',
      'code': Diagnostics.code(error),
    }, level: 'error');
    return previous?.call(error, stack) ?? false;
  };
}

/// Observe state changes and sparse audio processing counters, never PCM.
class DiagnosticObserver with WidgetsBindingObserver {
  DiagnosticObserver(this.room, this.updates) {
    room.addListener(_roomChanged);
    updates.addListener(_updateChanged);
    directNetwork.enabled.addListener(_routeChanged);
    directNetwork.androidStatus.addListener(_routeChanged);
    WidgetsBinding.instance.addObserver(this);
    Diagnostics.instance?.lifecycle =
        WidgetsBinding.instance.lifecycleState?.name ?? 'resumed';
    _routeChanged();
    _roomChanged();
  }
  final VoiceRoomController room;
  final TuoMengUpdateService updates;
  final _capture = CaptureDiagnostics();
  RoomConnectionPhase? _phase;
  UpdateCheckPhase? _update;
  Record? _audio;
  Set<String> _issues = {};
  int? _memberCount;

  void dispose() {
    _capture.dispose();
    room.removeListener(_roomChanged);
    updates.removeListener(_updateChanged);
    directNetwork.enabled.removeListener(_routeChanged);
    directNetwork.androidStatus.removeListener(_routeChanged);
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    Diagnostics.instance?.lifecycle = state.name;
    Diagnostics.instance?.reportLifecycle();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(Diagnostics.instance?.flush());
    }
  }

  void _routeChanged() {
    Diagnostics.event('network.route', {
      'phase': 'changed',
      'direct': directNetwork.supported && directNetwork.enabled.value,
      if (Platform.isAndroid) 'route': directNetwork.androidStatus.value.name,
    });
  }

  void _updateChanged() {
    final phase = updates.state.phase;
    if (phase == _update) return;
    _update = phase;
    Diagnostics.event('app.update', {
      'phase': phase.name,
    }, level: phase == UpdateCheckPhase.error ? 'warn' : 'info');
  }

  static String _pick(String? value) =>
      value == null || value.isEmpty || value == 'default'
      ? 'system'
      : 'manual';

  void _roomChanged() {
    if (!room.initialized) return;
    final phase = room.connectionPhase;
    Diagnostics.instance?.connected = phase == RoomConnectionPhase.connected;
    final members = room.serverSnapshot?.members.length;
    if (phase != _phase || members != _memberCount) {
      _phase = phase;
      _memberCount = members;
      Diagnostics.event('voice.state', {
        'phase': phase.name,
        'count': ?members,
        'connected': phase == RoomConnectionPhase.connected,
        'muted': room.isManualMuted,
        'publishing': room.isMicActivelyPublishing,
      });
    }
    if (Platform.isWindows) {
      _capture.observe(
        phase == RoomConnectionPhase.connected &&
                room.isCapturingAudio &&
                Diagnostics.instance?.enabled == true
            ? room.mediaParticipantCount
            : null,
      );
    }
    final audio = room.settings.audioProcessing;
    final state = (
      gain: room.settings.microphoneGainPercent,
      agc: audio.autoGainControl,
      echo: audio.echoCancellation,
      noise: audio.noiseSuppression,
      enhanced: room.settings.enhancedNoiseSuppression,
      legacy: room.settings.legacyEcho,
      suppress: room.settings.playbackSuppressionEnabled,
      balance: room.settings.autoBalanceTeammates,
      muted: room.isManualMuted,
      deafened: room.isDeafened,
      hostMuted: room.isHostMuted,
      interrupted: room.isInterruptedBySystem,
      publishing: room.isMicActivelyPublishing,
      permission: room.micPermission.name,
      input: _pick(room.settings.selectedInputDeviceId),
      output: _pick(room.settings.selectedOutputDeviceId),
      outputRoute: room.currentOutputRoute.name,
      voiceMode: room.inputMode.name,
      quality: room.settings.voiceQuality.kbps,
      deviceCount: room.audioDevices.length,
    );
    if (state != _audio) {
      _audio = state;
      Diagnostics.event('audio.state', {
        'muted': state.muted,
        'deafened': state.deafened,
        'hostMuted': state.hostMuted,
        'interrupted': state.interrupted,
        'publishing': state.publishing,
        'permission': state.permission,
        'input': state.input,
        'output': state.output,
        'outputRoute': state.outputRoute,
        'voiceMode': state.voiceMode,
        'quality': state.quality,
        'deviceCount': state.deviceCount,
        'gainPercent': state.gain,
        'autoGain': state.agc,
        'echoCancellation': state.echo,
        'noiseSuppression': state.noise,
        'enhancedNoise': state.enhanced,
        'legacyEcho': state.legacy,
        'suppressPlayback': state.suppress,
        'balance': state.balance,
      });
    }
    final issues = {
      if (room.audioDeviceWarning != null) 'device',
      if (room.microphoneError != null) 'microphone',
      if (room.microphoneGainError != null) 'gain',
      if (room.voiceQualityError != null) 'quality',
      if (room.isInterruptedBySystem) 'interruption',
    };
    for (final key in issues.difference(_issues)) {
      Diagnostics.event('audio.issue', {
        'reason': key,
        'phase': 'start',
      }, level: 'warn');
    }
    for (final key in _issues.difference(issues)) {
      Diagnostics.event('audio.issue', {'reason': key, 'phase': 'restored'});
    }
    _issues = issues;
  }
}
