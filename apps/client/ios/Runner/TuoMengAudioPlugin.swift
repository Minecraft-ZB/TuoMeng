import AVFoundation
import Flutter
import UIKit

/// 《托梦》（TuoMeng）iOS 原生音频会话、麦克风权限、蓝牙/扬声器/听筒路由与系统来电中断恢复插件。
///
/// 契约对齐：`apps/client/lib/platform/platform_bridge.dart`
/// - MethodChannel: `io.github.minecraftzb.tuomeng/platform`
/// - EventChannel:  `io.github.minecraftzb.tuomeng/platform_events`
///
/// 安全约束：
/// - 仅负责原生 `AVAudioSession` 会话激活、路由切换、权限与系统事件转发；
/// - 绝不绕过 Dart 层 `VoiceAudioPolicy` 手动静音锁自动开麦。
@objc public final class TuoMengAudioPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, AVAudioPlayerDelegate {
  private static let methodChannelName = "io.github.minecraftzb.tuomeng/platform"
  private static let eventChannelName = "io.github.minecraftzb.tuomeng/platform_events"

  private static let speakerDeviceId = "ios_speaker"
  private static let earpieceDeviceId = "ios_earpiece"

  private static let allowedExternalSchemes: Set<String> = [
    "https",
    "http",
    "itms-beta",
    "tuomeng",
  ]

  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?
  private var observersRegistered = false
  private var isCallSessionActive = false
  private var isInterrupted = false
  private var preferredOutputRoute: String?
  private var lastSessionConfig: [String: Any] = [:]
  private var channelCue: AVAudioPlayer?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: messenger
    )
    let eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: messenger
    )

    let instance = TuoMengAudioPlugin()
    instance.eventChannel = eventChannel
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    eventChannel.setStreamHandler(instance)
    instance.registerObserversIfNeeded()
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - FlutterStreamHandler

  public func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    eventSink = events
    registerObserversIfNeeded()
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  // MARK: - FlutterPlugin Method Dispatch

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "playChannelSound":
      if !isInterrupted, let bytes = call.arguments as? FlutterStandardTypedData {
        channelCue?.stop()
        channelCue = try? AVAudioPlayer(data: bytes.data)
        channelCue?.delegate = self
        if channelCue?.play() != true { channelCue = nil }
      }
      result(nil)

    case "checkMicrophonePermission":
      result(currentMicrophonePermissionState())

    case "requestMicrophonePermission":
      requestMicrophonePermission(result: result)

    case "openAppSettings":
      openAppSettings(result: result)

    case "startCallBackgroundSession":
      startCallBackgroundSession(
        args: call.arguments as? [String: Any],
        result: result
      )

    case "updateCallBackgroundSession":
      updateCallBackgroundSession(
        args: call.arguments as? [String: Any],
        result: result
      )

    case "stopCallBackgroundSession":
      stopCallBackgroundSession(result: result)

    case "listAudioDevices":
      result(listAudioDevices())

    case "getCurrentAudioOutputRoute":
      result(currentOutputRouteName())

    case "setAudioOutputRoute":
      setAudioOutputRoute(
        args: call.arguments as? [String: Any],
        result: result
      )

    case "selectAudioInputDevice":
      selectAudioInputDevice(
        args: call.arguments as? [String: Any],
        result: result
      )

    case "selectAudioOutputDevice":
      selectAudioOutputDevice(
        args: call.arguments as? [String: Any],
        result: result
      )

    case "openExternalUrl":
      openExternalUrl(
        args: call.arguments as? [String: Any],
        result: result
      )

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    guard channelCue === player else { return }
    channelCue = nil
    // A local leave cue can finish after the call's audio session was stopped.
    // Return focus without ever deactivating an ongoing or newly started call.
    if !isCallSessionActive && !isInterrupted {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  // MARK: - Microphone Permission (iOS 13..16 AVAudioSession & iOS 17+ AVAudioApplication)

  private func currentMicrophonePermissionState() -> String {
    if #available(iOS 17.0, *) {
      switch AVAudioApplication.shared.recordPermission {
      case .granted:
        return "granted"
      case .denied:
        // iOS 拒绝一次后不会再弹窗，需引导前往系统设置页恢复。
        return "permanentlyDenied"
      case .undetermined:
        return "denied"
      @unknown default:
        return "denied"
      }
    } else {
      switch AVAudioSession.sharedInstance().recordPermission {
      case .granted:
        return "granted"
      case .denied:
        return "permanentlyDenied"
      case .undetermined:
        return "denied"
      @unknown default:
        return "denied"
      }
    }
  }

  private func requestMicrophonePermission(result: @escaping FlutterResult) {
    let current = currentMicrophonePermissionState()
    if current == "granted" || current == "permanentlyDenied" {
      result(current)
      return
    }

    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission { granted in
        DispatchQueue.main.async {
          result(granted ? "granted" : "permanentlyDenied")
        }
      }
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        DispatchQueue.main.async {
          result(granted ? "granted" : "permanentlyDenied")
        }
      }
    }
  }

  private func openAppSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: UIApplication.openSettingsURLString) else {
      result(false)
      return
    }
    DispatchQueue.main.async {
      UIApplication.shared.open(url, options: [:]) { success in
        result(success)
      }
    }
  }

  // MARK: - AVAudioSession Call Lifecycle

  private func startCallBackgroundSession(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    if let args = args {
      lastSessionConfig = args
    }
    isCallSessionActive = true
    isInterrupted = false
    registerObserversIfNeeded()

    do {
      try configureAndActivateVoiceSession()
      result(nil)
    } catch {
      result(
        FlutterError(
          code: "AUDIO_SESSION_START_FAILED",
          message: "配置 iOS 语音通话音频会话失败: \(error.localizedDescription)",
          details: nil
        )
      )
    }
  }

  private func updateCallBackgroundSession(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    if let args = args {
      lastSessionConfig = args
    }
    result(nil)
  }

  private func stopCallBackgroundSession(result: @escaping FlutterResult) {
    isCallSessionActive = false
    isInterrupted = false
    preferredOutputRoute = nil
    lastSessionConfig = [:]

    let session = AVAudioSession.sharedInstance()
    try? session.overrideOutputAudioPort(.none)

    do {
      try session.setActive(false, options: .notifyOthersOnDeactivation)
      result(nil)
    } catch {
      let nsError = error as NSError
      if nsError.code == AVAudioSession.ErrorCode.isBusy.rawValue {
        // LiveKit 底层音频单元正在同帧释放时短暂出现 isBusy，延迟重试归还音频焦点。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
          guard let self = self, !self.isCallSessionActive else {
            return
          }
          try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
          )
        }
        result(nil)
      } else {
        result(
          FlutterError(
            code: "AUDIO_SESSION_STOP_FAILED",
            message: "停用 iOS 音频会话失败: \(error.localizedDescription)",
            details: nil
          )
        )
      }
    }
  }

  /// 配置 `.playAndRecord` + `.voiceChat` + `[.allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]`。
  /// 保障边玩手游边听游戏声音，并同时支持蓝牙耳机通话与苹果原生回声消除。
  private func configureAndActivateVoiceSession() throws {
    let session = AVAudioSession.sharedInstance()
    let preferredOptions: AVAudioSession.CategoryOptions = [
      .allowBluetooth,
      .allowBluetoothA2DP,
      .mixWithOthers,
    ]
    do {
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: preferredOptions
      )
    } catch {
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: [.allowBluetooth, .mixWithOthers]
      )
    }

    try session.setActive(true)
    applyPreferredOutputRouteIfNeeded(session: session)
  }

  private func applyPreferredOutputRouteIfNeeded(session: AVAudioSession) {
    guard let preferred = preferredOutputRoute else {
      return
    }
    switch preferred {
    case "speaker":
      try? session.overrideOutputAudioPort(.speaker)
    case "earpiece":
      if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
        try? session.setPreferredInput(builtInMic)
      }
      try? session.overrideOutputAudioPort(.none)
    case "bluetooth":
      try? session.overrideOutputAudioPort(.none)
      if let btInput = findBluetoothInput(session: session) {
        try? session.setPreferredInput(btInput)
      }
    case "wiredHeadset":
      try? session.overrideOutputAudioPort(.none)
      if let wiredInput = findWiredInput(session: session) {
        try? session.setPreferredInput(wiredInput)
      }
    default:
      break
    }
  }

  // MARK: - Audio Devices & Output Route Switching

  private func currentOutputRouteName() -> String {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    for output in outputs {
      switch output.portType {
      case .builtInSpeaker:
        return "speaker"
      case .builtInReceiver:
        return "earpiece"
      case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
        return "bluetooth"
      case .headphones, .lineOut, .usbAudio, .carAudio:
        return "wiredHeadset"
      default:
        continue
      }
    }
    return "unknown"
  }

  private func routeName(for portType: AVAudioSession.Port) -> String {
    switch portType {
    case .builtInSpeaker:
      return "speaker"
    case .builtInReceiver:
      return "earpiece"
    case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
      return "bluetooth"
    case .headphones, .headsetMic, .lineOut, .usbAudio, .carAudio:
      return "wiredHeadset"
    default:
      return "unknown"
    }
  }

  private func isBluetoothPort(_ portType: AVAudioSession.Port) -> Bool {
    return portType == .bluetoothHFP ||
      portType == .bluetoothA2DP ||
      portType == .bluetoothLE
  }

  private func isWiredPort(_ portType: AVAudioSession.Port) -> Bool {
    return portType == .headphones ||
      portType == .headsetMic ||
      portType == .usbAudio ||
      portType == .lineOut ||
      portType == .carAudio
  }

  private func findBluetoothInput(session: AVAudioSession) -> AVAudioSessionPortDescription? {
    return session.availableInputs?.first(where: { isBluetoothPort($0.portType) })
  }

  private func findWiredInput(session: AVAudioSession) -> AVAudioSessionPortDescription? {
    return session.availableInputs?.first(where: { isWiredPort($0.portType) })
  }

  private func listAudioDevices() -> [[String: Any]] {
    let session = AVAudioSession.sharedInstance()
    let activeRoute = currentOutputRouteName()
    let currentOutputs = session.currentRoute.outputs
    let currentInputUids = Set(session.currentRoute.inputs.map { $0.uid })
    let availableInputs = session.availableInputs ?? []

    var devices: [[String: Any]] = []
    var seenOutputRoutes = Set<String>()

    // 1. 已连接的蓝牙设备（优先取当前输出或可用蓝牙输入名称）
    if let btOutput = currentOutputs.first(where: { isBluetoothPort($0.portType) }) {
      devices.append([
        "id": btOutput.uid,
        "label": btOutput.portName.isEmpty ? "蓝牙耳机" : btOutput.portName,
        "kind": "output",
        "route": "bluetooth",
        "isDefault": false,
        "isActive": activeRoute == "bluetooth",
      ])
      seenOutputRoutes.insert("bluetooth")
    } else if let btInput = findBluetoothInput(session: session) {
      devices.append([
        "id": btInput.uid,
        "label": btInput.portName.isEmpty ? "蓝牙耳机" : btInput.portName,
        "kind": "output",
        "route": "bluetooth",
        "isDefault": false,
        "isActive": activeRoute == "bluetooth",
      ])
      seenOutputRoutes.insert("bluetooth")
    }

    // 2. 已连接的有线耳机 / USB 音频设备
    if let wiredOutput = currentOutputs.first(where: { isWiredPort($0.portType) }) {
      devices.append([
        "id": wiredOutput.uid,
        "label": wiredOutput.portName.isEmpty ? "有线耳机" : wiredOutput.portName,
        "kind": "output",
        "route": "wiredHeadset",
        "isDefault": false,
        "isActive": activeRoute == "wiredHeadset",
      ])
      seenOutputRoutes.insert("wiredHeadset")
    } else if let wiredInput = findWiredInput(session: session) {
      devices.append([
        "id": wiredInput.uid,
        "label": wiredInput.portName.isEmpty ? "有线耳机" : wiredInput.portName,
        "kind": "output",
        "route": "wiredHeadset",
        "isDefault": false,
        "isActive": activeRoute == "wiredHeadset",
      ])
      seenOutputRoutes.insert("wiredHeadset")
    }

    // 3. 手机听筒（iPhone 或当前激活听筒时提供）
    let supportsEarpiece =
      UIDevice.current.userInterfaceIdiom == .phone || activeRoute == "earpiece"
    if supportsEarpiece && !seenOutputRoutes.contains("earpiece") {
      devices.append([
        "id": Self.earpieceDeviceId,
        "label": "听筒",
        "kind": "output",
        "route": "earpiece",
        "isDefault": true,
        "isActive": activeRoute == "earpiece",
      ])
      seenOutputRoutes.insert("earpiece")
    }

    // 4. 扬声器（始终可用）
    if !seenOutputRoutes.contains("speaker") {
      devices.append([
        "id": Self.speakerDeviceId,
        "label": "扬声器",
        "kind": "output",
        "route": "speaker",
        "isDefault": !supportsEarpiece,
        "isActive": activeRoute == "speaker",
      ])
      seenOutputRoutes.insert("speaker")
    }

    // 5. 可用输入麦克风设备
    for input in availableInputs {
      devices.append([
        "id": input.uid,
        "label": input.portName.isEmpty ? "默认麦克风" : input.portName,
        "kind": "input",
        "route": routeName(for: input.portType),
        "isDefault": input.portType == .builtInMic,
        "isActive": currentInputUids.contains(input.uid),
      ])
    }

    return devices
  }

  private func setAudioOutputRoute(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    guard let route = args?["route"] as? String else {
      result(false)
      return
    }
    let switched = switchAudioOutputRoute(to: route)
    result(switched)
  }

  private func switchAudioOutputRoute(to route: String) -> Bool {
    let session = AVAudioSession.sharedInstance()
    do {
      if session.category != .playAndRecord {
        try configureAndActivateVoiceSession()
      }

      switch route {
      case "speaker":
        try session.overrideOutputAudioPort(.speaker)
        preferredOutputRoute = "speaker"
        return true

      case "earpiece":
        if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
          try? session.setPreferredInput(builtInMic)
        }
        try session.overrideOutputAudioPort(.none)
        preferredOutputRoute = "earpiece"
        return true

      case "bluetooth":
        try session.overrideOutputAudioPort(.none)
        if let btInput = findBluetoothInput(session: session) {
          try session.setPreferredInput(btInput)
          preferredOutputRoute = "bluetooth"
          return true
        }
        if session.currentRoute.outputs.contains(where: { isBluetoothPort($0.portType) }) {
          preferredOutputRoute = "bluetooth"
          return true
        }
        return false

      case "wiredHeadset":
        try session.overrideOutputAudioPort(.none)
        if let wiredInput = findWiredInput(session: session) {
          try? session.setPreferredInput(wiredInput)
          preferredOutputRoute = "wiredHeadset"
          return true
        }
        if session.currentRoute.outputs.contains(where: { isWiredPort($0.portType) }) {
          preferredOutputRoute = "wiredHeadset"
          return true
        }
        return false

      default:
        return false
      }
    } catch {
      return false
    }
  }

  private func selectAudioInputDevice(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    guard let deviceId = args?["deviceId"] as? String, !deviceId.isEmpty else {
      result(false)
      return
    }
    let session = AVAudioSession.sharedInstance()
    guard let target = session.availableInputs?.first(where: { $0.uid == deviceId }) else {
      result(false)
      return
    }
    do {
      try session.setPreferredInput(target)
      result(true)
    } catch {
      result(false)
    }
  }

  private func selectAudioOutputDevice(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    guard let deviceId = args?["deviceId"] as? String, !deviceId.isEmpty else {
      result(false)
      return
    }
    if deviceId == Self.speakerDeviceId {
      result(switchAudioOutputRoute(to: "speaker"))
      return
    }
    if deviceId == Self.earpieceDeviceId {
      result(switchAudioOutputRoute(to: "earpiece"))
      return
    }
    let session = AVAudioSession.sharedInstance()
    if let btInput = findBluetoothInput(session: session), btInput.uid == deviceId {
      result(switchAudioOutputRoute(to: "bluetooth"))
      return
    }
    if let wiredInput = findWiredInput(session: session), wiredInput.uid == deviceId {
      result(switchAudioOutputRoute(to: "wiredHeadset"))
      return
    }
    if let output = session.currentRoute.outputs.first(where: { $0.uid == deviceId }) {
      result(switchAudioOutputRoute(to: routeName(for: output.portType)))
      return
    }
    result(false)
  }

  // MARK: - External URL (TestFlight / Project Links)

  private func openExternalUrl(
    args: [String: Any]?,
    result: @escaping FlutterResult
  ) {
    guard
      let raw = args?["url"] as? String,
      let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = url.scheme?.lowercased(),
      Self.allowedExternalSchemes.contains(scheme)
    else {
      result(false)
      return
    }

    DispatchQueue.main.async {
      UIApplication.shared.open(url, options: [:]) { success in
        result(success)
      }
    }
  }

  // MARK: - System Interruption, Route Change & App Lifecycle Observers

  private func registerObserversIfNeeded() {
    guard !observersRegistered else {
      return
    }
    observersRegistered = true

    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(handleAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance()
    )
    center.addObserver(
      self,
      selector: #selector(handleAudioRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance()
    )
    center.addObserver(
      self,
      selector: #selector(handleMediaServicesReset(_:)),
      name: AVAudioSession.mediaServicesWereResetNotification,
      object: AVAudioSession.sharedInstance()
    )
    center.addObserver(
      self,
      selector: #selector(handleAppDidEnterBackground(_:)),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(handleAppDidBecomeActive(_:)),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
  }

  @objc private func handleAudioInterruption(_ notification: Notification) {
    guard
      let userInfo = notification.userInfo,
      let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
      let interruptionType = AVAudioSession.InterruptionType(rawValue: typeRaw)
    else {
      return
    }

    switch interruptionType {
    case .began:
      isInterrupted = true
      emitEvent([
        "type": "audioInterruptionBegan",
        "timestampMs": currentTimestampMs(),
        "reason": "systemInterruption",
        "shouldResumeAudio": false,
        "activeRoute": currentOutputRouteName(),
      ])

    case .ended:
      isInterrupted = false
      let optionsRaw = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
      let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
      let systemShouldResume = options.contains(.shouldResume)

      var reactivated = false
      if isCallSessionActive {
        do {
          try configureAndActivateVoiceSession()
          reactivated = true
        } catch {
          reactivated = false
        }
      }

      // 通知 Dart 层恢复音频；Dart 层 VoiceAudioPolicy 保证绝不解除用户手动静音锁。
      let shouldResumeAudio = systemShouldResume || reactivated
      let reason = systemShouldResume
        ? "interruptionEndedShouldResume"
        : (reactivated ? "interruptionEndedReactivated" : "interruptionEndedNoResume")

      emitEvent([
        "type": "audioInterruptionEnded",
        "timestampMs": currentTimestampMs(),
        "reason": reason,
        "shouldResumeAudio": shouldResumeAudio,
        "activeRoute": currentOutputRouteName(),
      ])

    @unknown default:
      break
    }
  }

  @objc private func handleAudioRouteChange(_ notification: Notification) {
    let reasonRaw =
      notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
    let routeReason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown

    let reasonLabel: String
    switch routeReason {
    case .newDeviceAvailable:
      reasonLabel = "newDeviceAvailable"
    case .oldDeviceUnavailable:
      reasonLabel = "oldDeviceUnavailable"
    case .categoryChange:
      reasonLabel = "categoryChange"
    case .override:
      reasonLabel = "routeOverride"
    case .wakeFromSleep:
      reasonLabel = "wakeFromSleep"
    case .noSuitableRouteForCategory:
      reasonLabel = "noSuitableRouteForCategory"
    case .routeConfigurationChange:
      reasonLabel = "routeConfigurationChange"
    default:
      reasonLabel = "unknown"
    }

    let activeRoute = currentOutputRouteName()
    if routeReason == .oldDeviceUnavailable && preferredOutputRoute == "bluetooth" && activeRoute != "bluetooth" {
      preferredOutputRoute = nil
    }

    emitEvent([
      "type": "audioRouteChanged",
      "timestampMs": currentTimestampMs(),
      "reason": reasonLabel,
      "shouldResumeAudio": true,
      "activeRoute": activeRoute,
    ])

    // 若通话中输入麦克风设备完全丢失，额外通知 Dart 触发安全静音防止异常热麦。
    if routeReason == .oldDeviceUnavailable &&
      isCallSessionActive &&
      AVAudioSession.sharedInstance().currentRoute.inputs.isEmpty
    {
      emitEvent([
        "type": "audioDeviceLost",
        "timestampMs": currentTimestampMs(),
        "reason": "inputDeviceUnavailable",
        "shouldResumeAudio": false,
        "activeRoute": activeRoute,
      ])
    }
  }

  @objc private func handleMediaServicesReset(_ notification: Notification) {
    guard isCallSessionActive else {
      return
    }
    try? configureAndActivateVoiceSession()
    emitEvent([
      "type": "audioRouteChanged",
      "timestampMs": currentTimestampMs(),
      "reason": "mediaServicesReset",
      "shouldResumeAudio": true,
      "activeRoute": currentOutputRouteName(),
    ])
  }

  @objc private func handleAppDidEnterBackground(_ notification: Notification) {
    emitEvent([
      "type": "appEnteredBackground",
      "timestampMs": currentTimestampMs(),
      "reason": "appBackground",
      "shouldResumeAudio": true,
      "activeRoute": currentOutputRouteName(),
    ])
  }

  @objc private func handleAppDidBecomeActive(_ notification: Notification) {
    // 兜底：若系统在挂起期间结束了来电中断而未补发 .ended，回前台时自动重新激活音频会话。
    if isCallSessionActive && isInterrupted {
      isInterrupted = false
      let reactivated = (try? configureAndActivateVoiceSession()) != nil
      emitEvent([
        "type": "audioInterruptionEnded",
        "timestampMs": currentTimestampMs(),
        "reason": "foregroundRecovery",
        "shouldResumeAudio": reactivated,
        "activeRoute": currentOutputRouteName(),
      ])
    }

    emitEvent([
      "type": "appResumed",
      "timestampMs": currentTimestampMs(),
      "reason": "appActive",
      "shouldResumeAudio": true,
      "activeRoute": currentOutputRouteName(),
    ])
  }

  private func emitEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(payload)
    }
  }

  private func currentTimestampMs() -> Int64 {
    return Int64(Date().timeIntervalSince1970 * 1000)
  }
}
