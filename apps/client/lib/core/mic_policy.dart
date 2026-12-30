import 'models.dart';

/// 麦克风发送与静音优先级策略引擎（Shift Left 核心防错状态机）。
///
/// 铁律：
/// 1. **手动静音优先级最高**：一旦用户手动开启静音（`manualMuted == true`），
///    无论断网重连、来电/音频中断结束、切换输入模式、切换耳机/音频设备，还是解除闭耳，
///    都**绝对不得自动开麦**，除非用户本人显式取消静音。
/// 2. **闭耳（Deafen）**期间不发送麦克风声音，且远端播放音量强制为 0；
///    解除闭耳后恢复到之前的 `manualMuted` 状态（如果原本就手动静音，依然保持静音）。
/// 3. **房主硬禁麦（HostMuted）**由服务端强制约束，未解除前禁止开麦。
/// 4. **PTT 异常或设备丢失**：强制触发安全静音，防止意外热麦。
class VoiceAudioPolicy {
  VoiceAudioPolicy({
    bool manualMuted = false,
    bool deafened = false,
    bool hostMuted = false,
    VoiceInputMode inputMode = VoiceInputMode.vad,
    bool pttTransmitting = false,
    bool interruptedBySystem = false,
  })  : _manualMuted = manualMuted,
        _deafened = deafened,
        _hostMuted = hostMuted,
        _inputMode = inputMode,
        _pttTransmitting = pttTransmitting,
        _interruptedBySystem = interruptedBySystem;

  bool _manualMuted;
  bool _deafened;
  bool _hostMuted;
  VoiceInputMode _inputMode;
  bool _pttTransmitting;
  bool _interruptedBySystem;

  bool get manualMuted => _manualMuted;
  bool get deafened => _deafened;
  bool get hostMuted => _hostMuted;
  VoiceInputMode get inputMode => _inputMode;
  bool get pttTransmitting => _pttTransmitting;
  bool get interruptedBySystem => _interruptedBySystem;

  /// 当前是否应当向 LiveKit 发布/打开本地麦克风音轨。
  bool get shouldPublishMicrophone {
    if (_manualMuted || _deafened || _hostMuted || _interruptedBySystem) {
      return false;
    }
    if (_inputMode == VoiceInputMode.ptt) {
      return _pttTransmitting;
    }
    return true;
  }

  /// 当前是否应该屏蔽所有远端声音播放（闭耳或系统通话中断）。
  bool get shouldSilenceRemoteAudio => _deafened || _interruptedBySystem;

  /// 用户显式设置手动静音。
  void setManualMuted(bool muted) {
    _manualMuted = muted;
    if (muted) {
      _pttTransmitting = false;
    }
  }

  /// 用户显式切换手动静音。
  void toggleManualMuted() {
    setManualMuted(!_manualMuted);
  }

  /// 用户显式设置闭耳（不改写 `_manualMuted`，确保解除闭耳时不破坏用户的手动静音意图）。
  void setDeafened(bool deafened) {
    _deafened = deafened;
    if (deafened) {
      _pttTransmitting = false;
    }
  }

  void toggleDeafened() {
    setDeafened(!_deafened);
  }

  /// 同步服务端房主硬禁麦状态。
  void setHostMuted(bool muted) {
    _hostMuted = muted;
    if (muted) {
      _pttTransmitting = false;
    }
  }

  /// 切换自由麦（VAD）与按键说话（PTT）。
  void setInputMode(VoiceInputMode mode) {
    _inputMode = mode;
    if (mode == VoiceInputMode.ptt) {
      _pttTransmitting = false;
    }
  }

  /// 更新按键说话状态（仅在未手动静音、未闭耳、未被房主禁麦时生效）。
  void setPttTransmitting(bool active) {
    if (!active) {
      _pttTransmitting = false;
      return;
    }
    if (_manualMuted || _deafened || _hostMuted || _interruptedBySystem) {
      _pttTransmitting = false;
      return;
    }
    _pttTransmitting = true;
  }

  /// 断网重连成功回调：严格保持 `_manualMuted` 与 `_deafened`，并重置短暂 PTT 按压态防误开麦。
  void onReconnected({bool? serverHostMuted}) {
    if (serverHostMuted != null) {
      _hostMuted = serverHostMuted;
    }
    _pttTransmitting = false;
    // 严禁修改 _manualMuted！
  }

  /// 系统来电或音频焦点中断开始。
  void onSystemInterruptionBegan() {
    _interruptedBySystem = true;
    _pttTransmitting = false;
  }

  /// 系统来电或音频中断结束：仅恢复中断标记，绝不修改 `_manualMuted`。
  void onSystemInterruptionEnded() {
    _interruptedBySystem = false;
    _pttTransmitting = false;
    // 严禁修改 _manualMuted！
  }

  /// 音频输出路由切换（如蓝牙耳机切换扬声器/有线耳机）：绝不修改 `_manualMuted`。
  void onAudioRouteChanged() {
    // 严禁修改 _manualMuted！
  }

  /// 输入设备丢失或 PTT 轮询异常：触发安全静音，防止切到笔记本内置麦造成意外热麦。
  void triggerSafeMute() {
    _manualMuted = true;
    _pttTransmitting = false;
  }

  /// Room admission may only add restrictions. A join's default 'false'
  /// must never count as the user's express consent to open the microphone.
  void enterRoom({required bool muted, required bool deafened, required bool hostMuted}) {
    resetForLeave();
    if (muted) setManualMuted(true);
    if (deafened) setDeafened(true);
    setHostMuted(hostMuted);
  }

  /// Only transient room state is cleared. Manual mute and deafen belong to
  /// the local device, including across failure, takeover and rapid rejoin.
  void resetForLeave() {
    _hostMuted = false;
    _pttTransmitting = false;
    _interruptedBySystem = false;
  }
}
