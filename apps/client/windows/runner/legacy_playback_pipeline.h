#pragma once

#include "echo_canceller.h"
#include "playback_timing.h"
#include "room_echo_guard.h"

namespace tuomeng {

// One instance per active, unmuted device pair. Only aggregate measurements
// can be observed from the settings panel. No audio samples leave this path.
struct LegacyPlaybackPipeline {
  explicit LegacyPlaybackPipeline(EchoMode choice) : mode(choice), engine(choice) {}

  EchoMode mode;
  EchoCanceller engine;
  RoomEchoGuard guard;
  bool recognized = false;
  int linear_lock = 0;
  float previous_gain = 1;
  PlaybackTimeline timeline;
  std::atomic<uint64_t> last_mic{0}, last_sound{0}, match{0}, overlap{0};
  std::atomic<int> delay{-1}, reduction{-1};
  double before = 0;
  double after = 0;
  uint64_t last_report = 0;

  bool Process(int frames, float* samples, int64_t tick, uint64_t now) {
    last_mic.store(now);
    const int margin = mode == EchoMode::bluetooth ? 20 : 8;
    PlaybackTimeline::Block block;
    timeline.Read(tick, margin, block);
    return ProcessReference(frames, samples, block, now);
  }

  bool ProcessReference(int frames, float* samples,
                        const PlaybackTimeline::Block& block, uint64_t now) {
    const int margin = mode == EchoMode::bluetooth ? 20 : 8;
    float peak = 0.0f;
    for (float sample : block) {
      peak = std::max(peak, std::abs(sample));
      engine.Reference(sample);
    }
    if (peak > 0.00001f) last_sound.store(now);
    double power = 0;
    for (int i = 0; i < frames; ++i) power += samples[i] * samples[i];
    const auto decision = mode == EchoMode::headphones ? RoomEchoGuard::Decision{} :
        guard.Inspect(block, samples, frames, mode == EchoMode::bluetooth);
    engine.Process(samples, frames);
    // Keep the original sample cancellation in charge when its model
    // tracks consistently. Use the secondary path for poor acoustic fits.
    if (engine.matched()) linear_lock = std::min(280, linear_lock + 1);
    else if (linear_lock) --linear_lock;
    const bool residual = decision.gain < 1 && linear_lock < 20;
    recognized = engine.matched() || residual;
    if (!recognized || !std::isfinite(power)) {
      previous_gain = 1;
      return false;
    }
    if (residual) {
      const int ramp = std::max(1, frames / 16);
      for (int i = 0; i < frames; ++i) {
        const float mix = static_cast<float>(std::min(ramp, i + 1)) / static_cast<float>(ramp);
        samples[i] *= previous_gain + mix * (decision.gain - previous_gain);
      }
    }
    previous_gain = residual ? decision.gain : 1.0f;
    const int lag = residual ? decision.delay : engine.delay_ms();
    delay.store(lag < 0 ? -1 : lag + margin);
    const bool both = !residual && (decision.overlap || engine.double_talk());
    if (both) overlap.store(now);
    if (now - match.load() > 250) {
      before = after = 0;
      last_report = 0;
    }
    before += power;
    for (int i = 0; i < frames; ++i) after += samples[i] * samples[i];
    if (last_report == 0 || now - last_report >= 150) {
      const double ratio = (before + 1.0e-10) / (after + 1.0e-10);
      const double db = 10 * std::log10(ratio);
      reduction.store(std::isfinite(db) ?
          static_cast<int>(std::clamp(db + 0.5, 0.0, 60.0)) : -1);
      last_report = now;
      before = after = 0;
    }
    match.store(now);
    return !both;
  }
};

}  // namespace tuomeng
