#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <map>

#include "chat_clipboard.h"
#include "win32_window.h"
#include "game_tools.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;
  GameTools game_tools_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> audio_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> network_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> shell_channel_;
  std::string pending_invite_;
  bool shell_ready_ = false;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> clipboard_channel_;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> paste_result_;
  std::shared_ptr<tuomeng::paste::Request> paste_request_;
  int32_t drop_session_ = 0;
  std::vector<std::shared_ptr<tuomeng::paste::Request>> drop_requests_;
  flutter::EncodableList AddDrafts(tuomeng::paste::Request& request);
  std::map<std::string, tuomeng::paste::File> draft_files_;
  uint64_t next_file_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
