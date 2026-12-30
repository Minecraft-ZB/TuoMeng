#ifndef RUNNER_ECHO_CANCELLER_H_
#define RUNNER_ECHO_CANCELLER_H_

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>

namespace tuomeng {

enum class EchoMode { headphones, speaker, bluetooth };

// A residual echo canceller after WebRTC, not a second microphone or a
// delayed copy of the outgoing stream. Both methods run on the same thread.
// All state is fixed-size. Keep this object off the audio thread's stack.
class EchoCanceller {
 public:
  explicit EchoCanceller(EchoMode mode = EchoMode::bluetooth) : mode_(mode) {}

  // Single-channel, normalized 48 kHz render stream, including silent gaps.
  void Reference(float sample) {
    if (mode_ == EchoMode::headphones) return;
    if (!std::isfinite(sample)) sample = 0.0f;
    sample = std::clamp(sample, -1.0f, 1.0f);
    low_ += 0.15f * (sample - low_);
    if (std::abs(low_) < 1.0e-20f) low_ = 0.0f;
    raw_[write_] = sample;
    smooth_[write_] = low_;
    write_ = (write_ + 1) & kMask;
    pending_ = std::min(kRing, pending_ + 1);
  }

  // Each block is exactly 10 ms. The capture stays at its original rate.
  // Never wait for a later frame to decide what to send.
  void Process(float* mic, int frames) {
    double_talk_ = false;
    matched_ = false;
    if (mode_ == EchoMode::headphones || !mic || frames < 80 || frames > 960) {
      return;
    }
    // Render packets can be batched differently from the capture callbacks.
    // Advance the path's origin on the capture clock, not at each packet.
    if (model_.count) {
      model_.delay += pending_ - kFrame;
      if (++misses_ > 200 || model_.delay < -kFrame || model_.delay > kMaxLag) {
        model_ = Model{};
      }
    }
    if (candidate_age_ < 18) candidate_delay_ += pending_ - kFrame;
    pending_ = 0;
    if (cooldown_) --cooldown_;
    candidate_age_ = std::min(100, candidate_age_ + 1);
    for (int i = 0; i < frames; ++i) {
      if (!std::isfinite(mic[i])) mic[i] = 0.0f;
    }
    std::move(history_.begin() + kFrame, history_.end(), history_.begin());
    float* current = history_.data() + kTrain;
    for (int i = 0; i < kFrame; ++i) {
      const int t = i * frames;
      const int j = t / kFrame;
      const float a = mic[j];
      const float b = mic[std::min(j + 1, frames - 1)];
      const float x = a + (b - a) * (static_cast<float>(t % kFrame) / kFrame);
      current[i] = std::isfinite(x) ? std::clamp(x, -32768.0f, 32768.0f) : 0.0f;
    }
    const float energy = Power(current, kFrame);
    if (energy < 1.0e-9f) return;

    Prediction predicted{};
    Match fit = Align<kFrame, kTrack>(model_, predicted);
    // Train only on older blocks. A different talker's current words cannot
    // train a filter which is immediately used to remove those same words.
    const bool uncertain = misses_ == 1 && fit.score < 0.86f && age_ >= 12;
    if (!cooldown_ && (fit.score < 0.18f || uncertain || ++age_ >= 25)) {
      age_ = 0;
      cooldown_ = 4;
      if (startup_ < 4) {
        ++startup_;
        cooldown_ = 1;
      }
      const Model candidate = Learn();
      Prediction trial{};
      const Match test = Align<kFrame, kTrack>(candidate, trial);
      // Accept a clearly explained path, or matching delay estimates
      // from two disjoint windows when both parties started speaking.
      const bool agrees = std::abs(candidate.delay - model_.delay) < 64;
      const bool stable = candidate_age_ < 18 && candidate_age_ >= 7 &&
                          (!model_.count || agrees || candidate.score > 0.90f) &&
                          std::abs(candidate.delay - candidate_delay_) < 14;
      const bool clear = candidate.score > (model_.count && !agrees ? 0.95f : 0.89f)
                         && test.score > 0.62f;
      if (candidate_age_ >= 7 && candidate.count) {
        candidate_delay_ = candidate.delay;
        candidate_age_ = 0;
      }
      const bool enough = model_.count ||
                          Power(history_.data(), kTrain - kFrame) > 1.0e-8f;
      const bool keep_lock = model_.count && !agrees && fit.score > 0.2f;
      const bool ambiguous = candidate.periodic || startup_ < 4;
      if (enough && (clear || stable) && !keep_lock && test.score > 0.12f &&
          test.score > fit.score + 0.025f &&
          (!ambiguous || Detail(candidate.delay, std::max(1, kFrame / frames)) > 0.06f)) {
        model_ = candidate;
        predicted = trial;
        fit = test;
      }
    }
    if (fit.score < 0.072f) return;
    if (fit.score < 0.86f) {
      std::array<float, 6 * kFrame + 7> recent{};
      const Match stable = Align<6 * kFrame, 3>(model_, recent);
      if (stable.score < 0.13f || stable.gain < 0.15f) return;
      fit.shift = stable.shift;
      fit.gain = std::clamp(stable.gain, 0.65f * fit.gain, 1.45f * fit.gain);
    }
    misses_ = 0;
    model_.delay += fit.shift;
    matched_ = true;
    double_talk_ = fit.score < 0.86f;
    float gain = fit.gain;
    gain *= std::clamp((fit.score - 0.072f) / 0.095f, 0.0f, 1.0f);
    const float* echo = predicted.data() + kTrack - fit.shift;
    std::array<float, 960> correction;
    for (int i = 0; i < frames; ++i) {
      const int t = i * kFrame;
      const int j = t / frames;
      const float phase = static_cast<float>(t % frames) / static_cast<float>(frames);
      correction[i] = gain * (echo[j] + (echo[j + 1] - echo[j]) * phase);
    }
    // Bound the correction locally as well. A 10 ms block may span a
    // capture dropout or a transition to a muted input.
    for (int part = 0; part < 5; ++part) {
      const int start = frames * part / 5;
      const int end = frames * (part + 1) / 5;
      const float incoming = Power(mic + start, end - start);
      const float estimate = Power(correction.data() + start, end - start);
      if (incoming < 1.0e-9f || estimate > incoming * 2.25f) continue;
      for (int j = start; j < end; ++j) {
        if (mic[j] != 0.0f) {
          mic[j] = std::clamp(mic[j] - correction[j], -32768.0f, 32767.0f);
        }
      }
    }
  }

  int delay_ms() const {
    return model_.count ? std::max(0, (model_.delay + 24) / 48) : -1;
  }
  bool matched() const { return matched_; }
  bool double_talk() const { return double_talk_; }

 private:
  static constexpr int kFrame = 480;
  static constexpr int kRing = 65536;
  static constexpr int kMask = kRing - 1;
  static constexpr int kTrain = 7 * kFrame;
  static constexpr int kWindow = kTrain + kFrame;
  static constexpr int kMaxLag = 1200 * 48;
  static constexpr int kTrack = 8;
  static constexpr int kStep = 12;  // 4 kHz for the coarse search only
  static constexpr int kN = kTrain / kStep;
  static constexpr int kGrid = kMaxLag / kStep;
  static_assert(kMaxLag + kWindow + kTrack < kRing);
  using Prediction = std::array<float, kFrame + 2 * kTrack + 1>;
  using Render = std::array<float, kRing>;

  struct Tap {
    int offset = 0;
    bool smooth = false;
    float gain = 0.0f;
  };
  struct Model {
    int delay = 0;
    bool periodic = false;
    float score = 0.0f;
    int count = 0;
    std::array<Tap, 7> taps{};
  };
  struct Match {
    float score = 0.0f;
    float gain = 0.0f;
    int shift = 0;
  };

  static float Power(const float* x, int n) {
    float p = 0.0f;
    for (int i = 0; i < n; ++i) p += x[i] * x[i];
    return p;
  }

  // A wide, normalized search for the direct sound, then matching pursuit
  // around it for separate paths through the speaker, desk and walls.
  Model Learn() const {
    Model result;
    const float energy = Power(history_.data(), kTrain);
    if (energy < 1.0e-8f) return result;
    std::array<float, kGrid + kN> grid;
    const int limit = mode_ == EchoMode::bluetooth ? kGrid : 600 * 48 / kStep;
    const int start = write_ - kWindow;
    float prev = 0;
    for (int i = -limit; i < kN; ++i) {
      float sum = 0.0f;
      for (int j = 0; j < kStep; ++j) {
        sum += raw_[(start + i * kStep + j) & kMask];
      }
      grid[kGrid + i] = sum - 0.62f * prev;
      prev = sum;
    }
    std::array<float, kTrain> residual;
    std::copy_n(history_.data(), kTrain, residual.data());
    for (auto& tap : result.taps) {
      std::array<float, kN> y;
      prev = 0;
      for (int i = 0; i < kN; ++i) {
        float sum = 0.0f;
        for (int j = 0; j < kStep; ++j) sum += residual[i * kStep + j];
        y[i] = i ? sum - 0.62f * prev : 0.0f;
        prev = sum;
      }
      const float power = Power(y.data(), kN);
      if (power < 1.0e-8f) break;
      if (!result.count) {
        for (int delta = 10; delta < 55; ++delta) {
          float cross = 0.0f;
          for (int i = delta; i < kN; ++i) cross += y[i] * y[i - delta];
          if (std::abs(cross) > 0.43f * power) result.periodic = true;
        }
      }
      const int anchor = result.delay / kStep;
      const int first = result.count ? std::max(0, anchor - 32) : 0;
      const int last = result.count ? std::min(limit, anchor + 160) : limit;
      float best = result.count ? 0.032f : 0.12f;
      int peak = -1;
      double p = Power(grid.data() + kGrid - first, kN);
      for (int lag = first; lag <= last; ++lag) {
        const float* x = grid.data() + kGrid - lag;
        if (lag != first) p += static_cast<double>(x[0]) * x[0] -
                               static_cast<double>(x[kN]) * x[kN];
        if (p < 1.0e-6) continue;
        // Independent accumulators allow a vectorized correlation even
        // with precise floating-point math on the Windows compiler.
        static_assert(kN % 4 == 0);
        float a = 0.0f, b = 0.0f, c = 0.0f, d = 0.0f;
        for (int i = 0; i < kN; i += 4) {
          a += x[i] * y[i];
          b += x[i + 1] * y[i + 1];
          c += x[i + 2] * y[i + 2];
          d += x[i + 3] * y[i + 3];
        }
        const float cross = a + b + c + d;
        const float score = cross * cross / (power * static_cast<float>(p));
        if (score > best) {
          best = score;
          peak = lag * kStep;
        }
      }
      if (peak < 0) break;
      // Restore sample precision. Two basis shapes per path accommodate
      // both direct and bandwidth-limited renderers. Select with a sparse
      // sample grid, then estimate the coefficient at the full rate.
      int selected = -1;
      float reduction = 0.0f;
      for (bool low : {false, true}) {
        const Render& source = low ? smooth_ : raw_;
        for (int lag = std::max(0, peak - kStep); lag <= peak + kStep; ++lag) {
          float dot = 0.0f;
          float norm = 0.0f;
          for (int i = 0; i < kTrain; i += 5) {
            const float x = source[(start - lag + i) & kMask];
            dot += x * residual[i];
            norm += x * x;
          }
          if (norm > 1.0e-8f && dot * dot > reduction * norm) {
            reduction = dot * dot / norm;
            selected = lag;
            tap.smooth = low;
          }
        }
      }
      if (selected < 0) break;
      const Render& r = tap.smooth ? smooth_ : raw_;
      float norm = 0.0f;
      float dot = 0.0f;
      for (int i = 0; i < kTrain; ++i) {
        const float x = r[(start - selected + i) & kMask];
        norm += x * x;
        dot += x * residual[i];
      }
      if (norm < 1.0e-8f || dot * dot < norm * energy * 0.005f) break;
      if (!result.count) result.delay = selected;
      tap.offset = selected - result.delay;
      tap.gain = dot / norm;
      ++result.count;
      for (int i = 0; i < kTrain; ++i) {
        residual[i] -= tap.gain * r[(start - selected + i) & kMask];
      }
    }
    result.score = 1.0f - Power(residual.data(), kTrain) / energy;
    return result;
  }

  // A stored delay never triggers cancellation on its own. Test the
  // estimated echo against a separate block, permitting slow clock drift.
  // During overlap use longer-term coherence and much tighter lag bounds
  // so an unrelated vowel cannot pull the delay along with its pitch.
  template <int Frames, int Lead>
  Match Align(const Model& model, std::array<float, Frames + 2 * Lead + 1>& signal) const {
    Match best;
    if (!model.count) return best;
    const int base = write_ - Frames - model.delay - Lead;
    for (int n = 0; n < model.count; ++n) {
      const auto& tap = model.taps[n];
      const Render& render = tap.smooth ? smooth_ : raw_;
      const int size = std::min(static_cast<int>(signal.size()), write_ - base + tap.offset);
      for (int i = 0; i < size; ++i) {
        signal[i] += tap.gain * render[(base - tap.offset + i) & kMask];
      }
    }
    const float* voice = history_.data() + kWindow - Frames;
    const float energy = Power(voice, Frames);
    if (energy < 1.0e-9f) return best;
    for (int shift = -Lead; shift <= Lead; ++shift) {
      const float* x = signal.data() + Lead - shift;
      float dot = 0.0f;
      float norm = 0.0f;
      for (int i = 0; i < Frames; ++i) {
        dot += x[i] * voice[i];
        norm += x[i] * x[i];
      }
      if (norm < 1.0e-9f || dot <= 0.0f) continue;
      const float score = dot * dot / (norm * energy);
      if (score > best.score) best = Match{score, dot / norm, shift};
    }
    return best;
  }

  // Two different voices can sustain almost the same pitch. Reject a
  // periodic match unless short-time detail agrees at the same delay.
  // A third difference removes the smooth envelope and emphasizes the
  // less periodic innovations. h is about one capture sample at 48 kHz.
  float Detail(int delay, int h) const {
    float energy = 0.0f;
    float score = 0.0f;
    std::array<float, kTrain> y;
    for (int i = 3 * h; i < kTrain; ++i) {
      y[i] = history_[i] - 3.0f * history_[i - h] +
             3.0f * history_[i - 2 * h] - history_[i - 3 * h];
      energy += y[i] * y[i];
    }
    const int start = write_ - kWindow - delay;
    for (int step = -8; step <= 8; ++step) {
      const int base = start - step;
      float norm = 0.0f;
      float dot = 0.0f;
      for (int i = 3 * h; i < kTrain; ++i) {
        const int t = base + i;
        const float x = raw_[t & kMask] - 3.0f * raw_[(t - h) & kMask] +
                  3.0f * raw_[(t - 2 * h) & kMask] - raw_[(t - 3 * h) & kMask];
        norm += x * x;
        dot += x * y[i];
      }
      if (norm * energy > 1.0e-14f) {
        score = std::max(score, dot * dot / (norm * energy));
      }
    }
    return score;
  }

  EchoMode mode_;
  Render raw_{};
  Render smooth_{};
  std::array<float, kWindow> history_{};
  int write_ = 0;
  int pending_ = 0;
  int candidate_delay_ = -999;
  int candidate_age_ = 100;
  int misses_ = 0;
  int cooldown_ = 0;
  int age_ = 0;
  int startup_ = 0;
  float low_ = 0.0f;
  bool matched_ = false;
  bool double_talk_ = false;
  Model model_{};
};

}  // namespace tuomeng

#endif  // RUNNER_ECHO_CANCELLER_H_
