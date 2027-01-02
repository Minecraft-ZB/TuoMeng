#pragma once

#include <algorithm>
#include <cmath>

#include "acoustic_processor.h"
#include "capture_diagnostics.h"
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
  CapturePower power{};
  PlaybackTimeline::Coverage coverage{};
  PlaybackTimeline::Block trace_reference{};
  CaptureRepair repair = CaptureRepair::none;
  uint64_t reference_id = 0;
  int64_t last_tick = 0;
  unsigned muted_frames = 0;
  CaptureRepair pending = CaptureRepair::none;
  int margin() const { return mode == EchoMode::bluetooth ? 20 : 8; }

  // Render silence and a brief try-lock miss are not changes of device.
  // An actual new WASAPI client, however, must not inherit the old device's
  // room response. Never infer a failure from participant count or volume.
  void ObserveClock(int64_t tick, uint64_t reference) {
    if (reference && reference_id && reference != reference_id)
      pending = CaptureRepair::reference;
    if (reference) reference_id = reference;
    if (muted_frames >= 150)
      pending = CaptureRepair::resumed;
    else if (last_tick && !muted_frames &&
             std::abs(tick - last_tick - 480) > 5760)
      pending = CaptureRepair::clock;
    last_tick = tick;
    muted_frames = 0;
  }

  void Muted() {
    if (muted_frames < 150) ++muted_frames;
  }

  bool Recover(CaptureRepair reason) {
    if (!processor.Restart()) return false;
    before = after = 0;
    last_report = 0;
    last_sound.store(0);
    match.store(0);
    overlap.store(0);
    delay.store(-1);
    reduction.store(-1);
    repair = reason;
    return true;
  }

  bool Process(int frames, float* samples, int64_t tick, uint64_t now) {
    ObserveClock(tick, 0);
    PlaybackTimeline::Block block;
    timeline.Read(tick, margin(), block);
    return ProcessBlock(frames, samples, block, now);
  }

  bool ProcessBlock(int frames, float* samples,
                    const PlaybackTimeline::Block& block, uint64_t now) {
    valid = recognized = false;
    repair = CaptureRepair::none;
    if (frames != 480 || !samples) return false;
    if (pending != CaptureRepair::none) {
      if (!Recover(pending)) return false;
      pending = CaptureRepair::none;
    }
    last_mic.store(now);
    double input = 0, playback = 0, remaining = 0;
    for (int i = 0; i < frames; ++i) {
      input += samples[i] * samples[i];
      playback += block[i] * block[i];
    }
    const auto previous = processor.Adjustments();
    if (!processor.Process(block, samples)) {
      // Never forward the failed frame, even if a partial result exists.
      std::fill_n(samples, frames, 0.f);
      if (!Recover(CaptureRepair::processor) || !processor.Process(block, samples))
        return false;
    } else if (processor.Adjustments() != previous &&
               !AcousticProcessor::LegacyEcho()) {
      repair = CaptureRepair::realigned;
    }
    if (playback > 0.00001) last_sound.store(now);
    valid = true;
    for (int i = 0; i < frames; ++i) remaining += samples[i] * samples[i];
    constexpr double scale = 32768. * 32768.;
    power = {input / scale, playback, processor.ProcessedPower(), remaining / scale, 0};
    before = before * .9 + input;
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
