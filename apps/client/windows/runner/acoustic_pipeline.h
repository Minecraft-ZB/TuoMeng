#pragma once

#include <algorithm>
#include <cmath>

#include "acoustic_processor.h"
#include "playback_timing.h"
#include "echo_mode.h"

namespace tuomeng {

// No energy gate on the microphone. Only the optional gain above 100% and
// activity indication use the decision below. Processing is always full duplex.
struct PlaybackPipeline {
  explicit PlaybackPipeline(EchoMode choice, int flags = AcousticProcessor::kAll)
      : mode(choice), processor(flags) {}

  EchoMode mode;
  AcousticProcessor processor;
  PlaybackTimeline timeline;
  std::atomic<uint64_t> last_mic{0}, last_sound{0}, match{0}, overlap{0};
  std::atomic<int> delay{-1}, reduction{-1};
  bool recognized = false;
  bool valid = false;
  double before = 0, after = 0;
  uint64_t last_report = 0;
  int margin() const { return mode == EchoMode::bluetooth ? 20 : 8; }

  bool Process(int frames, float* samples, int64_t tick, uint64_t now) {
    PlaybackTimeline::Block block;
    timeline.Read(tick, margin(), block);
    return ProcessBlock(frames, samples, block, now);
  }

  bool ProcessBlock(int frames, float* samples,
                    const PlaybackTimeline::Block& block, uint64_t now) {
    valid = recognized = false;
    if (frames != 480 || !samples) return false;
    last_mic.store(now);
    double power = 0, playback = 0, remaining = 0;
    for (int i = 0; i < frames; ++i) {
      power += samples[i] * samples[i];
      playback += block[i] * block[i];
    }
    if (playback > 0.00001) last_sound.store(now);
    if (!processor.Process(block, samples)) return false;
    valid = true;
    for (int i = 0; i < frames; ++i) remaining += samples[i] * samples[i];
    before = before * .9 + power;
    after = after * .9 + remaining;
    const int lag = processor.Delay();
    const int db = static_cast<int>(std::clamp(
        10.0 * std::log10((before + 1) / (after + 1)) + .5, 0., 60.));
    if (lag <= 0 || !last_sound.load() || now - last_sound.load() > 900 ||
        before < 50000 || db < 2) return false;
    recognized = true;
    match.store(now);
    if (!last_report || now - last_report >= 100) {
      reduction.store(db);
      delay.store(lag + margin());
      last_report = now;
    }
    const bool far_only = db >= 8 && remaining < before * .05;
    if (!far_only) overlap.store(now);
    return far_only;
  }
};

}  // namespace tuomeng
