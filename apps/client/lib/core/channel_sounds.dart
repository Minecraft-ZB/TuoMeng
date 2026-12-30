import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum ChannelCue {
  join,
  leave,
  micOn,
  micOff,
  deafenOn,
  deafenOff,
  peerMicOn,
  peerMicOff,
}

/// Only announce confirmed membership changes. Repeated LiveKit snapshots
/// (e.g. new active speakers) and a reconnect's first roster stay silent.
class ChannelSounds {
  ChannelSounds({Future<void> Function(ChannelCue)? play})
    : _play = play ?? _playAsset;

  final Future<void> Function(ChannelCue) _play;
  bool _entered = false;
  bool _awaitingRoster = false;
  Set<String> _stable = {};
  Set<String> _latest = {};
  Timer? _pending;
  Timer? _quiet;

  void entered(Iterable<String> identities, {required bool audible}) {
    if (_entered) return;
    _entered = true;
    _awaitingRoster = false;
    _stable = _latest = identities.toSet();
    if (audible) _emit(ChannelCue.join);
  }

  void suspend() {
    _pending?.cancel();
    _awaitingRoster = true;
  }

  void silence() {
    _pending?.cancel();
    _stable = _latest;
  }

  // Button feedback is independent of the debounce window for group joins.
  void microphone({required bool muted, required bool audible, String? peer}) {
    if (!_entered || !audible) return;
    if (peer != null) {
      if (_awaitingRoster || !_latest.contains(peer)) return;
      unawaited(_tryPlay(muted ? ChannelCue.peerMicOff : ChannelCue.peerMicOn));
    } else {
      unawaited(_tryPlay(muted ? ChannelCue.micOff : ChannelCue.micOn));
    }
  }

  void headphones({required bool deafened, required bool audible}) {
    if (deafened) silence();
    if (!_entered || !audible) return;
    unawaited(_tryPlay(deafened ? ChannelCue.deafenOn : ChannelCue.deafenOff));
  }

  void roster(Iterable<String> identities, {required bool audible}) {
    if (!_entered) return;
    final next = identities.toSet();
    if (_awaitingRoster || !audible || (_quiet?.isActive ?? false)) {
      _awaitingRoster = false;
      _latest = next;
      silence();
      return;
    }
    if (setEquals(next, _latest)) return;
    _latest = next;
    _pending?.cancel();
    if (setEquals(next, _stable)) return;
    // Collapse a group entering together and cancel brief leave/rejoin pairs.
    final joining = next.any((id) => !_stable.contains(id));
    _pending = Timer(Duration(milliseconds: joining ? 250 : 850), () {
      _stable = _latest;
      _emit(joining ? ChannelCue.join : ChannelCue.leave);
    });
  }

  void left({required bool audible}) {
    final wasInCall = _entered;
    dispose();
    if (wasInCall && audible) unawaited(_tryPlay(ChannelCue.leave));
  }

  void _emit(ChannelCue cue) {
    _quiet?.cancel();
    _quiet = Timer(const Duration(milliseconds: 500), () => _quiet = null);
    unawaited(_tryPlay(cue));
  }

  Future<void> _tryPlay(ChannelCue cue) async {
    try {
      await _play(cue);
    } catch (_) {
      // A missing output device must never break the call or delay joining.
      debugPrint('托梦：未能播放频道提示音');
    }
  }

  void dispose() {
    _entered = false;
    _quiet?.cancel();
    _pending?.cancel();
    _stable = _latest = {};
  }
}

// No stream, device, audio focus or native player is opened at application boot.
Future<void> _playAsset(ChannelCue cue) async {
  if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) return;
  final data = await rootBundle.load('assets/sounds/${cue.name}.wav');
  final bytes = Uint8List.sublistView(data);
  if (Platform.isWindows) {
    await compute(_playWindowsWave, bytes);
  } else {
    const channel = MethodChannel('io.github.minecraftzb.tuomeng/platform');
    await channel.invokeMethod<void>('playChannelSound', bytes);
  }
}

// Keep the in-memory WAV alive for the complete WinMM call. Synchronous
// playback runs on a short-lived worker isolate, never on the Flutter UI.
void _playWindowsWave(Uint8List bytes) {
  const sndMemory = 0x0004;
  const sndNoDefault = 0x0002;
  final playSound = DynamicLibrary.open('winmm.dll')
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Void>, Uint32),
        int Function(Pointer<Uint8>, Pointer<Void>, int)
      >('PlaySoundW');
  final buffer = malloc<Uint8>(bytes.length);
  try {
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    if (playSound(buffer, nullptr, sndMemory | sndNoDefault) == 0) {
      throw StateError('系统音频不可用');
    }
  } finally {
    malloc.free(buffer);
  }
}
