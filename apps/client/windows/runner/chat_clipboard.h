#ifndef RUNNER_CHAT_CLIPBOARD_H_
#define RUNNER_CHAT_CLIPBOARD_H_

#include <windows.h>
#include <shellapi.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace tuomeng::paste {
constexpr UINT kComplete = WM_APP + 0x372;

struct File {
  std::string name;
  std::vector<uint8_t> bytes;
  std::shared_ptr<void> handle;
  int64_t size = 0;
};

struct Request {
  HWND window = nullptr;
  DWORD sequence = 0;
  int32_t drop_session = 0;
  std::vector<std::wstring> dropped_paths;
  std::atomic<bool> ready{false};
  const char* error = nullptr;
  std::vector<File> files;
};

std::shared_ptr<Request> Read(HWND window);
// Takes ownership of the WM_DROPFILES handle, even on failure.
std::shared_ptr<Request> Drop(HWND window, HDROP drop, int32_t session);
}  // namespace tuomeng::paste

#endif  // RUNNER_CHAT_CLIPBOARD_H_
