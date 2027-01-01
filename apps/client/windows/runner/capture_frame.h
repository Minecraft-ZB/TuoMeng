#pragma once

#include <algorithm>
#include <array>
#include <cmath>

#include "acoustic_pipeline.h"
#include "microphone_gain_filter.h"
#include "playback_suppression.h"

namespace tuomeng {

// One processor per track, never shared by an old and replacement sender.
// The microphone check calls this same function with the selected endpoints.
class CaptureFrame {
 public:
  explicit CaptureFrame(int flags) : pipeline(EchoMode::speaker, flags) {
    gain_.Initialize(1);
  }
  PlaybackPipeline pipeline;
  std::array<int16_t, 480> output{};
  bool far_only = false;

  bool Process(int64_t end_tick, const int16_t* input, int volume,
               bool* got_reference = nullptr) {
    PlaybackTimeline::Block samples{};
    std::copy_n(input, 480, samples.begin());
    far_only = ProcessPlaybackFrame(pipeline, samples.data(), end_tick,
                                     got_reference);
    if (!pipeline.valid || !gain_.Set(volume)) return false;
    gain_.Process(480, 480, samples.data(), far_only);
    for (size_t i = 0; i < samples.size(); ++i) {
      output[i] = static_cast<int16_t>(
          std::clamp(std::round(samples[i]), -32768.f, 32767.f));
      const double normalized = static_cast<double>(output[i]) / 32768.;
      pipeline.power.output += normalized * normalized;
    }
    return true;
  }

 private:
  MicrophoneGainFilter gain_;
};

}  // namespace tuomeng
