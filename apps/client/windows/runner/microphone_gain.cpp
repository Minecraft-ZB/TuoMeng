#include "microphone_gain.h"

#include <atomic>

#include "microphone_gain_filter.h"
#include "microphone_activity.h"
#include "playback_suppression.h"

// Use the same WebRTC instance as LiveKit. Keep third-party header warnings
// local to those headers; runner code still builds with /W4 /WX.
#ifdef _MSC_VER
#pragma warning(push, 0)
#endif
#include <flutter_common.h>
#include <flutter_webrtc.h>
#include <flutter_webrtc/flutter_web_r_t_c_plugin.h>
#ifdef _MSC_VER
#pragma warning(pop)
#endif

namespace {

class CaptureGain final : public libwebrtc::RTCAudioProcessing::CustomProcessing {
 public:
  void Initialize(int, int channels) override {
    mono_ = channels == 1;
    tuomeng::ResetPlaybackAnalysis();
    filter.Initialize(channels);
  }
  void Process(int, int frames, int capacity, float* buffer) override {
    const bool far_only = mono_ && tuomeng::SuppressPlayback(frames, capacity, buffer);
    filter.Process(frames, capacity, buffer, far_only);
    if (mono_ && activity.Measure(frames, capacity, buffer))
      voiced.fetch_add(1u, std::memory_order_relaxed);
    if (frames > 0 && frames <= capacity && buffer)
      frames_seen.fetch_add(1u, std::memory_order_relaxed);
  }
  void Reset(int) override {
    tuomeng::ResetPlaybackAnalysis();
    filter.Reset();
  }
  void Release() override { Initialize(0, 0); }

  tuomeng::MicrophoneGainFilter filter;
  tuomeng::MicrophoneActivity activity;
  // Only keep callback counts. Never retain samples or peak values here.
  std::atomic<uint32_t> frames_seen{0}, voiced{0};
  bool mono_ = false;
};

// m150 stores a non-owning callback pointer and can dereference a null
// replacement during registration. Outlive the plugin and bypass on shutdown.
CaptureGain capture;
bool attached = false;  // Flutter platform thread only.

}  // namespace

bool AttachMicrophoneProcessing() {
  if (attached) return true;
  auto* plugin = FlutterWebRTCPluginSharedInstance();
  if (!plugin) return false;
  auto audio = plugin->audio_processing();
  if (!audio.get()) return false;
  audio->SetCapturePostProcessing(&capture);
  attached = true;
  return true;
}

bool SetMicrophoneGain(int percent) {
  if (!tuomeng::MicrophoneGainFilter::Valid(percent)) return false;
  if (!attached && percent == 100) return true;
  if (!AttachMicrophoneProcessing()) return false;
  return capture.filter.Set(percent);
}

bool EnableMicrophoneActivity(bool enabled) {
  if (enabled && !AttachMicrophoneProcessing()) return false;
  capture.activity.Enable(enabled);
  return true;
}

int64_t MicrophoneCapturePulse() {
  if (!attached) return -1;
  const auto frames = capture.frames_seen.load(std::memory_order_relaxed);
  const auto voiced = capture.voiced.load(std::memory_order_relaxed);
  return (static_cast<int64_t>(voiced & 0x7fffffffu) << 32) | frames;
}

int TakeMicrophoneActivity() { return capture.activity.Take(); }

void ShutdownMicrophoneGain() {
  capture.activity.Enable(false);
  tuomeng::StopPlaybackSuppression();
  capture.filter.Set(100);
  attached = false;
}
