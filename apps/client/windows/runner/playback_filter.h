#ifndef RUNNER_PLAYBACK_FILTER_H_
#define RUNNER_PLAYBACK_FILTER_H_

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>

namespace tuomeng {

// 10 ms at 4 kHz. Only the analysis runs at this rate. The outgoing voice
// retains its original sample rate; the reference can never enter that buffer.
using AnalysisFrame = std::array<float, 40>;

class AnalysisSampler {
 public:
  // Fractional box integration also handles non-integral rates like 44.1 kHz.
  template <typename Emit>
  void Push(float sample, int rate, const Emit& emit) {
    if (rate < 4000 || rate > 384000) return;
    if (!std::isfinite(sample)) sample = 0.0f;
    // Native float surfaces can use either normalized or signed PCM units.
    // Correlation is amplitude-independent. Avoid clipping either convention.
    sample = std::clamp(sample, -32768.0f, 32768.0f);
    const int used = std::min(4000, rate - phase_);
    sum_ += sample * static_cast<float>(used);
    phase_ += used;
    if (phase_ == rate) {
      const float current = sum_ / static_cast<float>(rate);
      // Pre-emphasis reduces spurious matches on low, sustained notes.
      emit(current - 0.78f * previous_);
      previous_ = current;
      phase_ = 4000 - used;
      sum_ = sample * static_cast<float>(phase_);
    }
  }

 private:
  int phase_ = 0;
  float sum_ = 0.0f;
  float previous_ = 0.0f;
};

// Only the loopback worker owns this state. No allocations or unbounded
// searches. Match waveform polarity independently of speaker/mic wiring.
class PlaybackFilter {
 public:
  void Reference(float value) {
    idle_samples_ = 0;
    Append(value);
  }

  // WASAPI loopback can stop producing packets for silent output. A
  // Bluetooth speaker may still be playing the queued end of a sentence.
  // Advance the reference with silence, keeping its tail available for
  // matching. Ignore ordinary variations in worker wakeup time.
  static constexpr int kTailMs = 1080;
  void AdvanceIdle(int ms) {
    if (ms < 32) return;
    const int samples = std::min(ms, kTailMs) / 10 * 40;
    while (idle_samples_ < samples) {
      Append(0.0f);
      ++idle_samples_;
    }
  }

  float Analyze(const AnalysisFrame& block) {
    for (float& level : floors_) level = std::min(kInitialFloor, level + 0.00015f);
    std::move(mic_.begin() + 40, mic_.end(), mic_.begin());
    std::copy(block.begin(), block.end(), mic_.end() - 40);
    if (filled_ < kWindow) filled_ += 40;
    if (filled_ < kWindow || available_ < kWindow) return 1.0f;
    const float* last = reference_.data() + kSize + write_ - kWindow;
    const float mic_power = Power(mic_.data(), kWindow);
    if (mic_power < 1.0e-7f) return ClearMatch();
    // Reacquire up to one second of Bluetooth delay every 40 ms. In
    // between, track packet jitter and clock drift within a 40 ms radius.
    const bool sweep = (++ticks_ % 4) == 1;
    if (!sweep && delay_ < 0) return 1.0f;
    const int first = sweep ? 0 : std::max(0, delay_ - 160);
    const int end = std::min(available_ - kWindow, sweep ? kSize : delay_ + 160);
    if (first > end) return ClearMatch();
    float high = 0.0f;
    int best = first;
    double power = Power(last - first, kWindow);
    for (int lag = first; lag <= end; ++lag) {
      const float* ref = last - lag;
      if (lag != first) {
        power += static_cast<double>(ref[0]) * ref[0] -
                 static_cast<double>(ref[kWindow]) * ref[kWindow];
      }
      if (power < 1.0e-6) continue;
      const float cross = Dot(mic_.data(), ref, kWindow);
      const float score = cross * cross / (static_cast<float>(power) * mic_power);
      if (score > high) {
        high = score;
        best = lag;
      }
    }
    if (high < 0.16f) return ClearMatch();
    // Bluetooth clocks need not line up with our 4 kHz analysis grid.
    // Refine the single strongest lag, not the entire search window.
    std::array<float, kWindow> aligned{};
    const float* base = last - best;
    float shift = 0.0f;
    for (int quarter : {-2, -1, 1, 2}) {
      const int direction = quarter > 0 ? 1 : -1;
      if (best - direction < 0 || best - direction > available_ - kWindow) continue;
      const float fraction = std::abs(static_cast<float>(quarter)) * 0.25f;
      float cross = 0.0f;
      float energy = 0.0f;
      for (int i = 0; i < kWindow; ++i) {
        const float sample = base[i] + fraction * (base[i + direction] - base[i]);
        cross += mic_[i] * sample;
        energy += sample * sample;
      }
      if (energy < 1.0e-6f) continue;
      const float score = cross * cross / (mic_power * energy);
      if (score > high) {
        high = score;
        shift = static_cast<float>(quarter) * 0.25f;
      }
    }
    if (high < 0.22f) return ClearMatch();
    if (shift != 0.0f) {
      const int direction = shift > 0.0f ? 1 : -1;
      for (int i = 0; i < kWindow; ++i) {
        aligned[i] = base[i] + std::fabs(shift) * (base[i + direction] - base[i]);
      }
      base = aligned.data();
    }
    const float* tail = base + kWindow - 80;
    const float* voice = mic_.data() + kWindow - 80;
    const float recent_level = Power(voice, 80);
    const float ref_level = Power(tail, 80);
    if (recent_level < 1.0e-8f || ref_level < 1.0e-7f) return ClearMatch();
    float recent = std::min(1.0f, std::fabs(Dot(voice, tail, 80)) /
                                            std::sqrt(recent_level * ref_level));
    // A speaker, Bluetooth codec and room reflections all change the wave.
    // Validate a short multi-path prediction on unseen, recent audio. The
    // prediction never leaves this worker and is never mixed into the mic.
    if (high < 0.91f && recent > 0.32f) {
      RefineRoomMatch(last, best, mic_power, recent_level, high, recent);
    }
    // During double talk the old delay can still match, but the recent
    // residual grows sharply. Release immediately to preserve near speech.
    const float residual = 1.0f - recent * recent;
    const float sustained = std::max(0.0f, 1.0f - high);
    // Fractional offsets introduce interpolation loss. Treat those phases
    // separately so clock drift alone isn't mistaken for double talk.
    float& baseline = floors_[static_cast<size_t>(std::fabs(shift) * 4.0f)];
    if (recent < 0.48f || residual > baseline + 0.18f ||
        sustained > baseline + 0.105f) {
      return ClearMatch();
    }
    if (delay_ < 0 || std::abs(best - delay_) > 200) {
      matches_ = 0;
      locked_ = false;
    }
    delay_ = best;
    idle_ = 0;
    matches_ = std::min(10, matches_ + 1);
    if (matches_ < (locked_ ? 2 : 3)) return 1.0f;
    locked_ = true;
    // Hold the learned echo-only residual through a near phrase. Relearning
    // it immediately on double-talk would attenuate quiet words mid-sentence.
    baseline = std::min(baseline, sustained + 0.025f);
    const float agreement = 0.7f * std::sqrt(high) + 0.3f * recent;
    const float mix = std::clamp((agreement - 0.51f) / 0.36f, 0.0f, 1.0f);
    return 1.0f - 0.96f * mix * mix;
  }

 private:
  // The first few frames might already contain two people speaking. Do
  // not learn a generous error allowance from that initial mixture.
  static constexpr float kInitialFloor = 0.20f;
  static constexpr int kWindow = 320;
  static constexpr int kSize = kTailMs * 4;
  void Append(float value) {
    reference_[write_] = reference_[write_ + kSize] = value;
    write_ = (write_ + 1) % kSize;
    if (available_ < kSize) ++available_;
  }
  static float Dot(const float* a, const float* b, int count) {
    float sum = 0.0f;
    for (int i = 0; i < count; ++i) sum += a[i] * b[i];
    return sum;
  }
  static float Power(const float* a, int count) { return Dot(a, a, count); }

  void RefineRoomMatch(const float* last, int best, float mic_power,
                       float recent_power, float& score, float& recent) const {
    // Sparse matching pursuit. Fit on 60 ms, then require the same speaker
    // response to explain the latest 20 ms, which may contain near speech.
    constexpr int fit = kWindow - 80;
    const int first = std::max(0, best - 8);
    const int end = std::min(available_ - kWindow, best + 96);
    auto residual = mic_;
    for (int tap = 0; tap < 6; ++tap) {
      int winner = -1;
      float reduction = 0.01f * mic_power;
      float weight = 0.0f;
      for (int lag = first; lag <= end; ++lag) {
        const float* signal = last - lag;
        const float energy = Power(signal, fit);
        if (energy < 1.0e-6f) continue;
        const float cross = Dot(residual.data(), signal, fit);
        const float saved = cross * cross / energy;
        if (saved > reduction) {
          winner = lag;
          reduction = saved;
          weight = cross / energy;
        }
      }
      if (winner < 0) break;
      const float* signal = last - winner;
      for (int i = 0; i < kWindow; ++i) residual[i] -= weight * signal[i];
    }
    const float predicted = 1.0f - Power(residual.data(), kWindow) / mic_power;
    const float held_out = 1.0f - Power(residual.data() + fit, 80) / recent_power;
    if (predicted > score && held_out > 0.58f) {
      score = predicted;
      recent = std::sqrt(held_out);
    }
  }
  float ClearMatch() {
    // Retain timing, never attenuation, across a short speech pause. The
    // next syllable still needs consecutive, independent echo detections.
    if (locked_ && ++idle_ > 65) locked_ = false;
    if (!locked_) delay_ = -1;
    matches_ = 0;
    return 1.0f;
  }
  std::array<float, kSize * 2> reference_{};
  std::array<float, kWindow> mic_{};
  int write_ = 0;
  int available_ = 0;
  int idle_samples_ = 0;
  int filled_ = 0;
  int delay_ = -1;
  int matches_ = 0;
  bool locked_ = false;
  int idle_ = 0;
  unsigned ticks_ = 0;
  std::array<float, 3> floors_{kInitialFloor, kInitialFloor, kInitialFloor};
};

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_FILTER_H_
