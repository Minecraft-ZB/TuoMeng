#ifndef RUNNER_PLAYBACK_PIPELINE_H_
#define RUNNER_PLAYBACK_PIPELINE_H_

#include "echo_canceller.h"
#include "playback_timing.h"

namespace tuomeng {

// One instance per active, unmuted device pair. Only aggregate measurements
// can be observed from the settings panel. No audio samples leave this path.
struct PlaybackPipeline {
  explicit PlaybackPipeline(EchoMode choice) : mode(choice), engine(choice) {}

  EchoMode mode;
  EchoCanceller engine;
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
    float peak = 0.0f;
    for (float sample : block) {
      peak = std::max(peak, std::abs(sample));
      engine.Reference(sample);
    }
    if (peak > 0.00001f) last_sound.store(now);
    double power = 0;
    for (int i = 0; i < frames; ++i) power += samples[i] * samples[i];
    engine.Process(samples, frames);
    if (!engine.matched() || !std::isfinite(power)) return false;
    const int lag = engine.delay_ms();
    delay.store(lag < 0 ? -1 : lag + margin);
    if (engine.double_talk()) overlap.store(now);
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
    return !engine.double_talk();
  }
};

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_PIPELINE_H_
