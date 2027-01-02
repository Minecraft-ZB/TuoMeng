#include "application_loopback_capturer.h"
#include "screen_source.h"

// The SDK's default Windows factory falls back to full-system sound when a
// selected window disappears. Only an explicitly selected display may do so.
namespace flutter_webrtc_plugin {
std::unique_ptr<LoopbackCapturer> CreateLoopbackCapturer(
    const std::string& source_id) {
  auto capture = std::make_unique<ApplicationLoopbackCapturer>();
  if (source_id != "display") {
    const DWORD pid = tuomeng::ScreenWindowPid(source_id, nullptr);
    if (!pid || pid == GetCurrentProcessId()) return nullptr;
    capture->SetTargetProcessId(pid);
  }
  return capture;
}
}  // namespace flutter_webrtc_plugin
