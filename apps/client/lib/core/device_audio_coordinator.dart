import '../platform/platform_bridge.dart';

/// Serializes native device changes. A disconnected pinned microphone never
/// switches to a different input without the owner's consent.
class DeviceAudioCoordinator {
  List<PlatformAudioDevice> available = const [];
  AudioOutputRoute route = AudioOutputRoute.unknown;
  String? input, output, warning;
  bool settingsVisible = false, loaded = false;
  Future<void>? _tail;
  Future<void> enqueue(Future<void> Function() change) {
    final pending = (_tail ?? Future<void>.value()).then((_) => change());
    // Preserve the error on pending for this caller. A failed device change
    // must not poison every later notification.
    _tail = pending.then<void>(
      (_) {},
      onError: (Object error) {
        warning = '设备状态同步失败，请检查音频设置';
      },
    );
    return pending;
  }

  List<PlatformAudioDevice> get inputs => available
      .where((d) => d.kind == AudioDeviceKind.input)
      .toList(growable: false);
  List<PlatformAudioDevice> get outputs => available
      .where((d) => d.kind == AudioDeviceKind.output)
      .toList(growable: false);
  static bool followsSystem(String? id) =>
      id == null || id.isEmpty || id == 'default';
  static String? resolve(List<PlatformAudioDevice> devices, String? id) {
    final follow = followsSystem(id);
    return devices
        .where(
          (d) => !followsSystem(d.id) && (follow ? d.isDefault : d.id == id),
        )
        .firstOrNull
        ?.id;
  }

  ({String? input, String? output, bool lost, List<String> warnings}) plan(
    String? mic,
    String? speaker,
  ) {
    final selected = resolve(inputs, mic);
    final requested = resolve(outputs, speaker);
    final fallback = requested ?? resolve(outputs, null);
    return (
      input: selected,
      output: fallback,
      lost: input != null && !inputs.any((d) => d.id == input),
      warnings: [
        if (selected == null)
          followsSystem(mic) ? '找不到默认麦克风，请检查系统设置。' : '固定的麦克风已离线，请重新连接或改为跟随系统。',
        if (fallback == null)
          '找不到输出设备，请检查耳机或音箱。'
        else if (requested == null)
          '固定的输出设备已离线，暂时使用系统默认输出。',
      ],
    );
  }
}
