#ifndef RUNNER_ROOM_ECHO_GUARD_H_
#define RUNNER_ROOM_ECHO_GUARD_H_

#include <algorithm>
#include <array>
#include <cmath>

namespace tuomeng {

// A loudspeaker can reverse polarity, reshape the spectrum and produce many
// arrivals. Do not insist on an accurate sample-by-sample prediction before
// recognizing it. Measure the path on the same render/capture pair as the
// linear canceller. No capture delay, allocation or device access here.
class RoomEchoGuard {
 public:
  struct Decision {
    int delay = -1;
    float gain = 1;
    bool overlap = false;
  };

  RoomEchoGuard() {
    for (int i = 0; i < kBands; ++i) {
      coeff_[i] = static_cast<float>(2 * std::cos((i + 1) * 0.0942477796076938));
    }
    for (int i = 0; i < kWindow; ++i) {
      window_[i] = static_cast<float>(0.5 - 0.5 * std::cos(i * 6.283185307179586 /
          (kWindow - 1)));
    }
  }

  Decision Inspect(const std::array<float, 480>& reference, const float* mic,
                   int frames, bool bluetooth) {
    if (frames < 80 || frames > 960) return {};
    std::move(voice_.begin() + 80, voice_.end(), voice_.begin());
    std::move(y_.begin() + 40, y_.end(), y_.begin());
    for (int j = 0; j < 80; ++j) {
      float r = 0, v = 0;
      for (int i = j * 6; i < (j + 1) * 6; ++i) r += reference[i];
      const int begin = j * frames / 80;
      const int end = (j + 1) * frames / 80;
      for (int i = begin; i < end; ++i) {
        if (std::isfinite(mic[i])) v += mic[i];
      }
      render_[at_] = r / 6;
      voice_[kWindow - 80 + j] = v / static_cast<float>(end - begin);
      at_ = (at_ + 1) & kMask;
      if (j % 2) {
        const float xx = render_[(at_ - 2) & kMask] + render_[(at_ - 1) & kMask];
        const float yy = voice_[kWindow - 81 + j] + voice_[kWindow - 80 + j];
        const int index = ((at_ - 2) & kMask) / 2;
        x_[index] = x_[index + kRing / 2] = xx - 0.82f * prev_x_;
        y_[kTrain - 40 + j / 2] = yy - 0.82f * prev_y_;
        prev_x_ = xx;
        prev_y_ = yy;
      }
    }
    powers_[pos_] = Dot(y_.data() + kTrain - 40, y_.data() + kTrain - 40, 40);
    pos_ = (pos_ + 1) % 24;
    if (age_ < 500) ++age_;
    if (age_ > 145) {
      lag_ = -1;
      level_ = 0;
    }
    if (candidate_age_ < 100) ++candidate_age_;
    const int head = at_ / 2 + kRing / 2 - kTrain;
    const float energy = Dot(y_.data(), y_.data(), kTrain);
    if (talk_ > 0) --talk_;
    if (energy < 1.0e-10f) return {};
    // A persistent path only needs a narrow local search. A global search
    // uses the last 60 ms and permits either sign of acoustic coupling.
    const int max_lag = bluetooth ? 4800 : 2400;
    const bool scan = --wait_ <= 0;
    if (scan) {
      wait_ = age_ < 8 && lag_ >= 0 ? 9 : 3;
      const auto best = Search(head, energy, 0, max_lag);
      if (best.score >= 0.32f) {
        const bool stable = candidate_age_ <= 14 &&
                            std::abs(candidate_ - best.offset) <= 12;
        const bool start = best.score > 0.45f && AlignedOnset(head, best.offset, energy);
        if (start || ((stable || best.score >= 0.60f) && HasDetail(head, best.offset))) {
          if (lag_ < 0 || std::abs(best.offset - lag_) <= 14 ||
              age_ > 6 || best.score > 0.70f) {
            if (std::abs(best.offset - lag_) > 14) level_ = 0;
            if (lag_ < 0) age_ = 0;
            lag_ = best.offset;
          }
        }
        candidate_ = best.offset;
        candidate_age_ = 0;
      }
    }
    if (lag_ < 0) return {};
    const auto path = Search(head, energy, std::max(0, lag_ - 8),
                             std::min(max_lag, lag_ + 8));
    if (path.score < 0.21f) return {};
    const int delay = path.offset;
    const float* signal = x_.data() + head - delay;
    const float tail = Dot(signal + kTrain - 60, signal + kTrain - 60, 60);
    if (tail < 1.0e-8f) return {};
    const float current = Dot(y_.data() + kTrain - 60, y_.data() + kTrain - 60, 60);
    if (current < 1.0e-10f) return {};
    const float corr = std::abs(Dot(signal + kTrain - 60,
        y_.data() + kTrain - 60, 60)) / std::sqrt(tail * current);

    // Compare the energy distribution across speech bands. Extra energy
    // where there is no render energy is evidence of a local talker.
    std::array<float, kWindow> speaker{}, input{};
    for (int i = 0; i < kWindow; ++i) {
      speaker[i] = render_[(at_ - 2 * delay - kWindow + i) & kMask] * window_[i];
      input[i] = voice_[i] * window_[i];
    }
    std::array<float, kBands> a{}, b{};
    float total_a = 0, total_b = 0, common = 0;
    for (int j = 0; j < kBands; ++j) {
      a[j] = Band(speaker, coeff_[j]);
      b[j] = Band(input, coeff_[j]);
      total_a += a[j];
      total_b += b[j];
      common += std::sqrt(a[j] * b[j]);
    }
    if (total_a < 1.0e-8f || total_b < 1.0e-9f) return {};
    const float similarity = common / std::sqrt(total_a * total_b);
    float foreign = 0;
    for (int j = 0; j < kBands; ++j) {
      const float local = b[j] / total_b;
      const float speaker_band = (a[j] + 0.32f * (a[std::max(0, j - 1)] +
                             a[std::min(kBands - 1, j + 1)])) / total_a;
      foreign += std::max(0.0f, local - 4.0f * speaker_band);
    }
    if (similarity < 0.52f || (path.score < 0.34f && corr < 0.33f)) return {};
    if (path.score > 0.42f && similarity > 0.72f && (!Periodic(y_.data()) || corr > 0.55f)) {
      age_ = 0;
      if (std::abs(delay - lag_) <= 2) lag_ = delay;
    }
    const float ratio = std::sqrt(current / tail);
    const bool louder = level_ > 0 && ratio > 2.6f * level_;
    if (path.score >= 0.40f && similarity > 0.74f && foreign < 0.09f) {
      if (level_ == 0) level_ = ratio;
      level_ += 0.12f * (std::clamp(ratio, 0.4f * level_, 2 * level_) - level_);
    }
    // Keep the foreground open across the gaps within a word. Hand off
    // to the linear canceller if new frequency bands or loudness indicate
    // another talker. Do not fit a new gain from that extra energy.
    if (level_ > 0 && (ratio > level_ * 2.75f || (foreign > 0.28f && corr < 0.21f)) &&
        similarity < 0.68f && current > level_ * level_ * tail * 0.4f) talk_ = 14;
    if (level_ > 0 && ratio > level_ * 4.0f && foreign > 0.08f && similarity < 0.86f) talk_ = 18;
    if (talk_ > 0 && (corr < 0.64f || similarity < 0.91f)) return {(delay + 2) / 4, 1.0f, true};
    const bool local_voice = foreign > 0.25f || similarity < 0.63f ||
                             (corr < 0.23f && similarity < 0.83f) ||
                             (louder && similarity < 0.80f);
    const bool same_path = corr > 0.46f && path.score > 0.42f && similarity > 0.56f &&
                           foreign < 0.36f && !louder;
    const bool mixed = local_voice && !same_path;
    return {(delay + 2) / 4, mixed ? 1.0f : 0.035f, mixed};
  }

 private:
  static constexpr int kTrain = 240, kWindow = 160, kBands = 31;
  static constexpr int kRing = 16384, kMask = kRing - 1;
  static_assert(kRing / 2 > kTrain + 4800);
  struct Peak {
    int offset = 0;
    float score = 0;
  };
  static float Dot(const float* x, const float* y, int count) {
    float a = 0, b = 0, c = 0, d = 0;
    for (int i = 0; i < count; i += 4) {
      a += x[i] * y[i]; b += x[i + 1] * y[i + 1];
      c += x[i + 2] * y[i + 2]; d += x[i + 3] * y[i + 3];
    }
    return a + b + c + d;
  }
  std::array<float, 24> powers_{};
  int pos_ = 0;
  // A matching onset after a quiet interval is independent evidence when
  // the first vowel is too periodic for a fine-grained waveform match.
  bool AlignedOnset(int head, int delay, float energy) const {
    if (delay < 60) return false;
    const float* start = x_.data() + head - delay;
    const float render = Dot(start, start, kTrain);
    float past = 0;
    for (int j = 0; j < 15; ++j) past += powers_[(pos_ + j) % 24];
    return render > 1e-6f && past < energy * 0.05f &&
           Dot(start - 720, start - 720, 600) < render * 0.02f;
  }
  static bool Periodic(const float* signal) {
    const float power = Dot(signal, signal, kTrain);
    if (power <= 1.0e-10f) return true;
    for (int d = 10; d < 55; ++d) {
      float p = 0;
      for (int i = d; i < kTrain; ++i) p += signal[i] * signal[i - d];
      if (std::abs(p) > 0.43f * power) return true;
    }
    return false;
  }
  bool HasDetail(int head, int lag) const {
    // Reject independent sustained vowels and tones. Compare the detail
    // above the pitch harmonics around an independently estimated delay.
    if (Periodic(y_.data()) && Periodic(x_.data() + head - lag)) return false;
    float peak = 0;
    for (int off = std::max(lag - 5, 0); off <= lag + 5; ++off) {
      const float* x = x_.data() + head - off;
      float xx = 0, xy = 0, yy = 0;
      for (int i = 2; i < kTrain; ++i) {
        const float a = x[i] - 2 * x[i - 1] + x[i - 2];
        const float b = y_[i] - 2 * y_[i - 1] + y_[i - 2];
        xx += a * a;
        xy += a * b;
        yy += b * b;
      }
      if (xx * yy > 1e-14f) peak = std::max(peak, xy * xy / (xx * yy));
    }
    return peak > 0.041f;
  }
  Peak Search(int head, float energy, int start, int end) const {
    Peak result;
    const float* first = x_.data() + head - start;
    double norm = 0;
    for (int i = 0; i < kTrain; ++i) norm += static_cast<double>(first[i]) * first[i];
    for (int lag = start; lag <= end; ++lag) {
      const float* x = x_.data() + head - lag;
      if (lag > start) norm += static_cast<double>(x[0]) * x[0] -
                              static_cast<double>(x[kTrain]) * x[kTrain];
      if (norm < 1.0e-7) continue;
      const float dot = Dot(x, y_.data(), kTrain);
      const float score = dot * dot / (static_cast<float>(norm) * energy);
      if (score > result.score) result = {lag, score};
    }
    result.score = std::sqrt(result.score);
    return result;
  }
  static float Band(const std::array<float, kWindow>& x, float c) {
    float a = 0, b = 0;
    for (float sample : x) {
      const float t = sample + c * a - b;
      b = a;
      a = t;
    }
    return std::max(0.0f, a * a + b * b - c * a * b);
  }
  std::array<float, kRing> render_{}, x_{};
  std::array<float, kTrain> y_{};
  std::array<float, kWindow> voice_{}, window_{};
  std::array<float, kBands> coeff_{};
  float prev_x_ = 0, prev_y_ = 0, level_ = 0;
  int at_ = 0, lag_ = -1, candidate_ = -100, candidate_age_ = 100;
  int talk_ = 0, age_ = 500, wait_ = 0;
};

}  // namespace tuomeng
#endif  // RUNNER_ROOM_ECHO_GUARD_H_
