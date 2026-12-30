#ifndef RUNNER_ECHO_TEST_AUDIO_H_
#define RUNNER_ECHO_TEST_AUDIO_H_

#include <memory>
#include <vector>

#include "playback_pipeline.h"

namespace tuomeng::selftest {

using Clip = std::vector<int16_t>;
constexpr int kRate = 48000;
constexpr int kFrames = 10 * kRate;

// Voices differ in speed. Leave a full second for the last Bluetooth tail.
// Keep normal speech at its original rate and fit longer utterances in full.
inline bool PlacePhrase(Clip& prompt, int start, const Clip& samples) {
  if (prompt.size() != kFrames || start < 0 || start > kFrames - 4 * kRate ||
      samples.empty() || samples.size() > 24000 * 12) return false;
  int peak = 0;
  for (auto x : samples) peak = std::max(peak, std::abs(static_cast<int>(x)));
  if (peak < 100) return false;
  const int n = static_cast<int>(samples.size());
  const int frames = std::min(4 * kRate, n * 2);
  for (int j = 0; j < frames; ++j) {
    const double at = static_cast<double>(j) * n / frames;
    const int left = static_cast<int>(at);
    const int right = std::min(left + 1, n - 1);
    const double x = samples[left] + (at - left) * (samples[right] - samples[left]);
    const double fade = std::min(1.0, (frames - j) / 600.0);
    prompt[start + j] = static_cast<int16_t>(x * fade * 16500.0 / peak);
  }
  return true;
}

struct Measurement {
  int reduction = -1;
  int matched_ms = 0;
  int delay_ms = -1;
  bool weak_reference = false;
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
    if (solo && pipeline.recognized) {
      ++matches;
      result.delay_ms = pipeline.delay.load();
    }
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
  result.matched_ms = matches * 10;
  result.weak_reference = before <= 5 * kRate * 100.0;
  if (!result.weak_reference && !result.clipped && !result.quiet) {
    result.reduction = static_cast<int>(std::clamp(
        std::round(10 * std::log10(before / std::max(1.0, after))), 0.0, 60.0));
  }
  return result;
}

}  // namespace tuomeng::selftest
#endif  // RUNNER_ECHO_TEST_AUDIO_H_
