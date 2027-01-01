import 'dart:async';

import 'package:flutter/services.dart';

/// Optional desktop features. Reading a Windows default must never initialize
/// the WebRTC engine or open either of the audio devices.
abstract interface class WindowsAudioControls {
  void watchDefaultDevices(bool enabled);
  Future<bool> setMicrophoneGain(int percent);
}

typedef DefaultEndpoints = ({String input, String output});

/// Independent of track creation. Changing this switch neither replaces the
/// microphone nor overrides the user's mute or push-to-talk state.
Future<bool> requestEnhancedNoiseSuppression(bool enabled) =>
    _setAudioSwitch('setEnhancedNoiseSuppression', enabled);

Future<bool> requestLegacyEcho(bool enabled) =>
    _setAudioSwitch('setLegacyEcho', enabled);

Future<bool> _setAudioSwitch(String method, bool enabled) async {
  try {
    return await const MethodChannel('tuomeng/windows_audio')
            .invokeMethod<bool>(method, enabled)
            .timeout(const Duration(seconds: 2)) ??
        false;
  } on Exception {
    return false;
  }
}

class WindowsAudioMonitor {
  WindowsAudioMonitor(
    this.onChange, {
    this.channel = const MethodChannel('tuomeng/windows_audio'),
    this.interval = const Duration(seconds: 1),
  });

  final void Function() onChange;
  final MethodChannel channel;
  final Duration interval;
  DefaultEndpoints? _current;
  Timer? _poll;
  Future<DefaultEndpoints?>? _reading;

  Future<DefaultEndpoints?> _read() async {
    try {
      final value = await channel.invokeMapMethod<String, String>(
        'readDefaults',
      );
      if (value?['input'] == null || value?['output'] == null) return null;
      return (input: value!['input']!, output: value['output']!);
    } on Exception {
      return null;
    }
  }

  Future<DefaultEndpoints?> _sample() =>
      _reading ??= _read().whenComplete(() => _reading = null);

  Future<DefaultEndpoints?> refresh() async {
    final value = await _sample();
    if (value != null) _current = value;
    return _current;
  }

  void watch(bool enabled) {
    if (!enabled) {
      _poll?.cancel();
      _poll = null;
      return;
    }
    _poll ??= Timer.periodic(interval, (timer) async {
      if (_reading != null) return;
      final next = await _sample();
      if (!timer.isActive || next == null || next == _current) return;
      _current = next;
      onChange();
    });
  }

  Future<bool> setGain(int percent) async {
    try {
      return await channel.invokeMethod<bool>(
            'setMicrophoneGain',
            percent.clamp(0, 200),
          ) ??
          false;
    } on Exception {
      return false;
    }
  }
}
