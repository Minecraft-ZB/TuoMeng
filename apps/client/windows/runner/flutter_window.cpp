#include "flutter_window.h"

#include <cstdint>
#include <optional>
#include <utility>
#include <variant>

#include "default_audio_devices.h"
#include "echo_test.h"
#include "flutter/generated_plugin_registrant.h"
#include "microphone_gain.h"
#ifdef TUOMENG_USE_APM
#include "acoustic_processor.h"
#include "capture_diagnostics.h"
#include "echo_trace.h"
#endif
#include "windows_cue.h"
#include "playback_suppression.h"
#include "physical_interfaces.h"
#include "screen_source.h"
#include "windows_shell.h"

namespace {
using Value = flutter::EncodableValue;

void HandleNetworkMethod(const flutter::MethodCall<Value>& call,
                         std::unique_ptr<flutter::MethodResult<Value>> result) {
  if (call.method_name() != "physicalInterfaces") {
    result->NotImplemented();
    return;
  }
  flutter::EncodableList indices;
  for (const auto index : PhysicalIpv4Interfaces()) indices.emplace_back(index);
  result->Success(Value(std::move(indices)));
}

void HandleAudioMethod(const flutter::MethodCall<Value>& call,
                       std::unique_ptr<flutter::MethodResult<Value>> result) {
  if (call.method_name() == "prepareDesktopSource") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args || !args->count(Value("id")) || !args->count(Value("window"))) {
      result->Error("desktop", "Missing source");
      return;
    }
    const auto* id = std::get_if<std::string>(&args->at(Value("id")));
    const auto* window = std::get_if<bool>(&args->at(Value("window")));
    if (!id || !window) {
      result->Error("desktop", "Invalid source");
      return;
    }
    RECT bounds{};
    if (*window) {
      if (!tuomeng::ScreenWindowPid(*id, &bounds)) {
        result->Error("desktop", "Window unavailable");
        return;
      }
    } else {
      bounds = tuomeng::ScreenSizeHint(*id);
    }
    result->Success(Value(flutter::EncodableList{
        Value(static_cast<int>(bounds.right - bounds.left)),
        Value(static_cast<int>(bounds.bottom - bounds.top))}));
    return;
  }
  if (call.method_name() == "playChannelSound") {
    const auto* wav = std::get_if<std::vector<uint8_t>>(call.arguments());
    result->Success(Value(wav && tuomeng::PlayCue(*wav)));
    return;
  }
  if (call.method_name() == "startEchoTest") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    const auto get = [args](const char* name) -> std::string {
      if (!args) return {};
      const auto item = args->find(Value(name));
      const auto* value = item == args->end() ? nullptr :
          std::get_if<std::string>(&item->second);
      return value ? *value : std::string{};
    };
    const auto number = [args](const char* name, int fallback) {
      if (!args) return fallback;
      const auto item = args->find(Value(name));
      const auto* value = item == args->end() ? nullptr :
          std::get_if<int32_t>(&item->second);
      return value ? *value : fallback;
    };
    result->Success(Value(tuomeng::selftest::Start(
        get("input"), get("output"), get("mode"),
        number("flags", 7), number("gain", 100))));
    return;
  }
  if (call.method_name() == "echoTestInfo") {
    const auto test = tuomeng::selftest::Read();
    result->Success(Value(flutter::EncodableMap{
        {Value("state"), Value(std::string(test.state))},
        {Value("elapsed"), Value(test.elapsed)},
        {Value("micOnly"), Value(test.mic_only)},
        {Value("level"), Value(test.level)},
        {Value("quiet"), Value(test.quiet)},
        {Value("clipped"), Value(test.clipped)},
        {Value("matchedMs"), Value(test.matched_ms)},
        {Value("delayMs"), Value(test.delay_ms)},
        {Value("weakReference"), Value(test.weak_reference)},
        {Value("bluetooth"), Value(test.bluetooth)},
        {Value("reduction"), Value(test.reduction)}}));
    return;
  }
  if (call.method_name() == "playEchoTest") {
    const auto* wet = std::get_if<bool>(call.arguments());
    result->Success(Value(wet && tuomeng::selftest::Play(*wet)));
    return;
  }
  if (call.method_name() == "stopEchoTest") {
    result->Success(Value(tuomeng::selftest::Stop()));
    return;
  }
  if (call.method_name() == "readDefaults") {
    const auto devices = ReadDefaultAudioDevices();
    if (!devices) {
      result->Error("audio_devices", "Unable to read default endpoints");
      return;
    }
    result->Success(Value(flutter::EncodableMap{
        {Value("input"), Value(devices->input_id)},
        {Value("output"), Value(devices->output_id)}}));
    return;
  }
  if (call.method_name() == "playbackSuppressionStatus") {
    result->Success(Value(std::string(tuomeng::PlaybackSuppressionStatus())));
    return;
  }
  if (call.method_name() == "playbackSuppressionInfo") {
    const auto info = tuomeng::ReadPlaybackInfo();
    result->Success(Value(flutter::EncodableMap{
        {Value("state"), Value(std::string(info.state))},
        {Value("mode"), Value(std::string(info.mode))},
        {Value("delayMs"), Value(info.delay_ms)},
        {Value("reductionDb"), Value(info.reduction_db)}}));
    return;
  }
  if (call.method_name() == "setPlaybackSuppression") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("audio_reference", "Expected playback settings");
      return;
    }
    const auto entry = args->find(Value("enabled"));
    const auto* enabled = entry == args->end()
        ? nullptr : std::get_if<bool>(&entry->second);
    if (!enabled) {
      result->Error("audio_reference", "Missing enabled flag");
      return;
    }
    const auto output = args->find(Value("outputDeviceId"));
    const auto* id = output == args->end()
        ? nullptr : std::get_if<std::string>(&output->second);
    const auto mode = args->find(Value("mode"));
    const auto* selected = mode == args->end()
        ? nullptr : std::get_if<std::string>(&mode->second);
    if (*enabled && !AttachMicrophoneProcessing()) {
      result->Success(Value(false));
      return;
    }
    result->Success(Value(tuomeng::ConfigurePlaybackSuppression(
        *enabled, id ? *id : std::string{}, selected ? *selected : "auto")));
    return;
  }
  if (call.method_name() == "enableMicrophoneActivity") {
    const auto* enabled = std::get_if<bool>(call.arguments());
    if (!enabled) {
      result->Error("audio_meter", "Expected enabled flag");
      return;
    }
    result->Success(Value(EnableMicrophoneActivity(*enabled)));
    return;
  }
  if (call.method_name() == "microphoneCapturePulse") {
    result->Success(Value(MicrophoneCapturePulse()));
    return;
  }
  if (call.method_name() == "takeMicrophoneActivity") {
    result->Success(Value(TakeMicrophoneActivity()));
    return;
  }
#ifdef TUOMENG_USE_APM
  if (call.method_name() == "takeEchoTrace") {
    tuomeng::EchoTrace::Chunk block;
    const auto now = GetTickCount64();
    if (!tuomeng::echo_trace.Take(now, block)) {
      result->Success(Value(tuomeng::echo_trace.active()));
      return;
    }
    result->Success(Value(flutter::EncodableMap{
        {Value("seq"), Value(block.seq)},
        {Value("age"), Value(static_cast<int>(now - block.start))},
        {Value("capture"), Value(block.capture)},
        {Value("render"), Value(static_cast<int64_t>(block.render))},
        {Value("delay"), Value(block.delay)},
        {Value("margin"), Value(block.margin)},
        {Value("gain"), Value(block.gain)},
        {Value("flags"), Value(std::vector<uint8_t>(block.flags.begin(), block.flags.end()))},
        {Value("audio"), Value(std::vector<uint8_t>(block.bytes.begin(), block.bytes.end()))}}));
    SecureZeroMemory(&block, sizeof(block));
    return;
  }
  if (call.method_name() == "captureDiagnostics") {
    const auto info = tuomeng::ReadCaptureDiagnostics();
    result->Success(Value(flutter::EncodableMap{
        {Value("active"), Value(info.active)},
        {Value("muted"), Value(info.muted)},
        {Value("flags"), Value(info.flags)},
        {Value("gainPercent"), Value(info.gain_percent)},
        {Value("enhancedNoise"), Value(info.enhanced_noise)},
        {Value("legacyEcho"), Value(info.legacy_echo)},
        {Value("session"), Value(info.session)},
        {Value("validFrames"), Value(info.valid)},
        {Value("mutedFrames"), Value(info.silent)},
        {Value("voicedFrames"), Value(info.voiced)},
        {Value("referenceFrames"), Value(info.references)},
        {Value("matchedFrames"), Value(info.matches)},
        {Value("discontinuities"), Value(info.discontinuities)},
        {Value("recoveries"), Value(info.recoveries)},
        {Value("reopens"), Value(info.reopens)},
        {Value("recoveryReason"), Value(info.recovery_reason)},
        {Value("ageMs"), Value(info.age_ms)},
        {Value("delayMs"), Value(info.delay_ms)},
        {Value("inputDbfs"), Value(info.input_dbfs)},
        {Value("referenceDbfs"), Value(info.reference_dbfs)},
        {Value("apmDbfs"), Value(info.apm_dbfs)},
        {Value("filteredDbfs"), Value(info.filtered_dbfs)},
        {Value("outputDbfs"), Value(info.output_dbfs)}}));
    return;
  }
  if (call.method_name() == "setLegacyEcho") {
    const auto* enable = std::get_if<bool>(call.arguments());
    result->Success(Value(enable &&
        tuomeng::AcousticProcessor::SetLegacyEcho(*enable)));
    return;
  }
  if (call.method_name() == "setEnhancedNoiseSuppression") {
    const auto* enable = std::get_if<bool>(call.arguments());
    result->Success(Value(enable &&
        tuomeng::AcousticProcessor::SetEnhancedNoiseSuppression(*enable)));
    return;
  }
#endif
  if (call.method_name() == "setMicrophoneGain") {
    const auto* percent = std::get_if<int32_t>(call.arguments());
    if (!percent || *percent < 0 || *percent > 200) {
      result->Error("audio_gain", "Expected a percentage from 0 to 200");
      return;
    }
    result->Success(Value(SetMicrophoneGain(*percent)));
    return;
  }
  result->NotImplemented();
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  shell_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "tuomeng/windows_shell",
      &flutter::StandardMethodCodec::GetInstance());
  shell_channel_->SetMethodCallHandler([this](const flutter::MethodCall<Value>& call,
      std::unique_ptr<flutter::MethodResult<Value>> reply) {
    const auto& method = call.method_name();
    if (method == "ready") {
      shell_ready_ = true;
      reply->Success(Value(pending_invite_));
      pending_invite_.clear();
    } else if (method == "getStartup") {
      reply->Success(Value(tuomeng::shell::Startup()));
    } else if (method == "setStartup") {
      const auto* value = std::get_if<bool>(call.arguments());
      bool enabled = value && *value;
      reply->Success(Value(value && tuomeng::shell::Startup(&enabled)));
#ifdef TUOMENG_USE_APM
    } else if (method == "echoTrace") {
      const auto* state = std::get_if<int32_t>(call.arguments());
      const bool enabled = state && (*state == 1 || *state == 2);
      const bool accepted = !enabled || *state == 2 || tuomeng::shell::TraceNotice(GetHandle());
      tuomeng::echo_trace.Set(enabled && accepted, GetTickCount64());
      reply->Success(Value(accepted));
#endif
    } else if (method == "trayHint" || method == "mention") {
      reply->Success(Value(tuomeng::shell::TrayHint(GetHandle(), method == "mention")));
    } else if (method == "freeBytes") {
      const auto* path = std::get_if<std::string>(call.arguments());
      const auto bytes = path ? tuomeng::shell::AvailableBytes(*path) : std::nullopt;
      if (bytes) reply->Success(Value(*bytes)); else reply->Success();
    } else {
      reply->NotImplemented();
    }
  });
#ifdef TUOMENG_USE_APM
  // Register callbacks only. No endpoint opens until a track is requested.
  AttachMicrophoneProcessing();
#endif
  audio_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "tuomeng/windows_audio",
      &flutter::StandardMethodCodec::GetInstance());
  audio_channel_->SetMethodCallHandler(HandleAudioMethod);
  network_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "tuomeng/network",
      &flutter::StandardMethodCodec::GetInstance());
  network_channel_->SetMethodCallHandler(HandleNetworkMethod);
  clipboard_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "tuomeng/chat_clipboard",
      &flutter::StandardMethodCodec::GetInstance());
  clipboard_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (call.method_name() == "setDropTarget") {
          const auto* session = std::get_if<int32_t>(call.arguments());
          drop_session_ = session && *session > 0 ? *session : 0;
          ::DragAcceptFiles(GetHandle(), drop_session_ != 0);
          result->Success();
          return;
        }
        if (call.method_name() == "release") {
          const auto* id = std::get_if<std::string>(call.arguments());
          if (id) draft_files_.erase(*id);
          result->Success();
          return;
        }
        if (call.method_name() == "readPart") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args || !args->count(Value("id")) || !args->count(Value("offset"))) {
            result->Error("unavailable", "Missing draft");
            return;
          }
          const auto* key = std::get_if<std::string>(&args->at(Value("id")));
          const auto item = key ? draft_files_.find(*key) : draft_files_.end();
          const auto& pos = args->at(Value("offset"));
          const int64_t offset = std::holds_alternative<int32_t>(pos)
              ? std::get<int32_t>(pos)
              : std::holds_alternative<int64_t>(pos) ? std::get<int64_t>(pos) : -1;
          if (item == draft_files_.end() || offset < 0 || offset >= item->second.size) {
            result->Error("unavailable", "Draft unavailable");
            return;
          }
          const auto raw = item->second.handle.get();
          LARGE_INTEGER seek{};
          seek.QuadPart = offset;
          const int64_t left = item->second.size - offset;
          const DWORD size = static_cast<DWORD>(left > 262144 ? 262144 : left);
          std::vector<uint8_t> block(size);
          DWORD count = 0;
          if (!::SetFilePointerEx(raw, seek, nullptr, FILE_BEGIN) ||
              !::ReadFile(raw, block.data(), size, &count, nullptr) || count != size) {
            result->Error("unavailable", "Draft read failed");
            return;
          }
          result->Success(Value(std::move(block)));
          return;
        }
        if (call.method_name() != "read") {
          result->NotImplemented();
          return;
        }
        if (paste_request_) {
          result->Error("unavailable", "Paste already in progress");
          return;
        }
        paste_request_ = tuomeng::paste::Read(GetHandle());
        if (!paste_request_) {
          result->Error("unavailable", "Clipboard unavailable");
          return;
        }
        paste_result_ = std::move(result);
      });
  game_tools_.Start(GetHandle(), flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  game_tools_.Stop();
  tuomeng::selftest::Stop(true);
  if (flutter_controller_) {
    if (shell_channel_) {
      shell_channel_->SetMethodCallHandler(nullptr);
      shell_channel_.reset();
    }
    if (clipboard_channel_) {
      ::DragAcceptFiles(GetHandle(), FALSE);
      drop_session_ = 0;
      drop_requests_.clear();
      clipboard_channel_->SetMethodCallHandler(nullptr);
      clipboard_channel_.reset();
      draft_files_.clear();
      paste_result_.reset();
      paste_request_.reset();
    }
    if (network_channel_) {
      network_channel_->SetMethodCallHandler(nullptr);
      network_channel_.reset();
    }
#ifdef TUOMENG_USE_APM
    tuomeng::echo_trace.Set(false, GetTickCount64());
#endif
    if (audio_channel_) {
      audio_channel_->SetMethodCallHandler(nullptr);
      audio_channel_.reset();
    }
    ShutdownMicrophoneGain();
    tuomeng::StopCues();
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

flutter::EncodableList FlutterWindow::AddDrafts(tuomeng::paste::Request& request) {
  flutter::EncodableList files;
  for (auto& item : request.files) {
    flutter::EncodableMap entry;
    entry.emplace(Value("name"), Value(std::move(item.name)));
    if (item.handle) {
      const std::string id = std::to_string(++next_file_);
      entry.emplace(Value("native"), Value(id));
      entry.emplace(Value("size"), Value(item.size));
      draft_files_.emplace(id, std::move(item));
    } else {
      entry.emplace(Value("bytes"), Value(std::move(item.bytes)));
    }
    files.emplace_back(std::move(entry));
  }
  return files;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_HOTKEY && game_tools_.Handle(wparam)) return 0;
  if (message == WM_DROPFILES) {
    auto request = tuomeng::paste::Drop(hwnd, reinterpret_cast<HDROP>(wparam),
                                        drop_session_);
    if (request) {
      drop_requests_.push_back(std::move(request));
    } else if (drop_session_ && clipboard_channel_) {
      clipboard_channel_->InvokeMethod("drop", std::make_unique<Value>(
          flutter::EncodableMap{{Value("session"), Value(drop_session_)}}));
    }
    return 0;
  }
  if (message == WM_COPYDATA && lparam && shell_channel_) {
    const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (data->dwData != tuomeng::shell::kInvite || !data->lpData ||
        data->cbData > tuomeng::shell::kMaxInvite) return FALSE;
    const std::string link(static_cast<const char*>(data->lpData), data->cbData);
    if (!tuomeng::shell::ValidLink(link)) return FALSE;
    if (shell_ready_) {
      shell_channel_->InvokeMethod("invite", std::make_unique<Value>(link));
    } else {
      pending_invite_ = link;
    }
    return TRUE;
  }
  if ((message == WM_SHOWWINDOW && !wparam) ||
      (message == WM_SIZE && wparam == SIZE_MINIMIZED)) {
    tuomeng::selftest::Stop();
  }
  // File I/O and PNG encoding finish on a worker. Only the owning platform
  // thread can deliver a MethodResult. A window message carries no pointers.
  if (message == tuomeng::paste::kComplete) {
    for (auto it = drop_requests_.begin(); it != drop_requests_.end();) {
      if (!(*it)->ready.load()) { ++it; continue; }
      auto request = std::move(*it);
      it = drop_requests_.erase(it);
      // A drop belongs to precisely one editable composer. A late result
      // must never follow the user to another channel.
      if (!clipboard_channel_ || request->drop_session != drop_session_) continue;
      flutter::EncodableMap drop{{Value("session"), Value(drop_session_)}};
      if (!request->error) drop.emplace(Value("files"), Value(AddDrafts(*request)));
      clipboard_channel_->InvokeMethod("drop", std::make_unique<Value>(std::move(drop)));
    }
    if (paste_request_ && paste_result_ && paste_request_->ready.load()) {
      auto request = std::move(paste_request_);
      auto reply = std::move(paste_result_);
      if (request->error) {
        reply->Error(request->error, "Paste unavailable");
      } else if (request->files.empty()) {
        reply->Success();
      } else {
        reply->Success(Value(AddDrafts(*request)));
      }
    }
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
