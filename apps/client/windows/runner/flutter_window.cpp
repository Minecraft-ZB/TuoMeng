#include "flutter_window.h"

#include <cstdint>
#include <optional>
#include <variant>

#include "default_audio_devices.h"
#include "flutter/generated_plugin_registrant.h"
#include "microphone_gain.h"

namespace {
using Value = flutter::EncodableValue;

void HandleAudioMethod(const flutter::MethodCall<Value>& call,
                       std::unique_ptr<flutter::MethodResult<Value>> result) {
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
  audio_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(), "tuomeng/windows_audio",
      &flutter::StandardMethodCodec::GetInstance());
  audio_channel_->SetMethodCallHandler(HandleAudioMethod);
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
  if (flutter_controller_) {
    if (audio_channel_) {
      audio_channel_->SetMethodCallHandler(nullptr);
      audio_channel_.reset();
    }
    ShutdownMicrophoneGain();
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
