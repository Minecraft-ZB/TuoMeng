#ifndef RUNNER_ECHO_TEST_AUDIO_H_
#define RUNNER_ECHO_TEST_AUDIO_H_

#include <memory>
#include <vector>

#include "playback_pipeline.h"

namespace tuomeng::selftest {

using Clip = std::vector<int16_t>;
constexpr int kRate = 48000;
constexpr int kFrames = 10 * kRate;

struct Measurement {
  int reduction = -1;
  bool quiet = true;
  bool clipped = false;
};

// Process the exact same samples the user can replay dry. Use only the
// generated prompt as reference. This is the live residual stage, with no
// WebRTC, volume gain, network or room involved.
inline Measurement Compare(const Clip& prompt, const Clip& raw, Clip& filtered,
                           PlaybackPipeline& pipeline) {
  Measurement result;
  if (raw.size() != kFrames || prompt.size() != kFrames ||
      filtered.size() != kFrames) return result;
  int matches = 0;
  double before = 0, after = 0;
  int loud = 0;
  for (int offset = 0; offset < kFrames; offset += 480) {
    const int64_t tick = 96000 + offset;
    pipeline.timeline.Begin(tick, kRate, false);
    PlaybackTimeline::Block block{};
    for (int j = 0; j < 480; ++j) {
      pipeline.timeline.Sample(prompt[offset + j] / 32768.0f);
      block[j] = static_cast<float>(raw[offset + j]);
      if (std::abs(block[j]) >= 32760) result.clipped = true;
      if (std::abs(block[j]) >= 100) ++loud;
    }
    pipeline.timeline.End();
    pipeline.Process(480, block.data(), tick + 480, 3000 + offset / 48);
    // The listener is asked to stay silent in the first five seconds.
    // Include unmatched blocks and convergence in this power comparison.
    const bool solo = offset < 5 * kRate;
    if (solo && pipeline.engine.matched()) ++matches;
    for (int j = 0; j < 480; ++j) {
      const auto i = offset + j;
      filtered[i] = static_cast<int16_t>(std::clamp(
          std::round(block[j]), -32768.0f, 32767.0f));
      if (solo) {
        before += static_cast<double>(raw[i]) * raw[i];
        after += static_cast<double>(filtered[i]) * filtered[i];
      }
    }
  }
  result.quiet = loud < 480;
  if (matches >= 20 && before > 5 * kRate * 100.0 && !result.clipped) {
    result.reduction = static_cast<int>(std::clamp(
        std::round(10 * std::log10(before / std::max(1.0, after))), 0.0, 60.0));
  }
  return result;
}

}  // namespace tuomeng::selftest
#endif  // RUNNER_ECHO_TEST_AUDIO_H_
