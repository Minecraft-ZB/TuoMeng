#ifndef RUNNER_PLAYBACK_TIMING_H_
#define RUNNER_PLAYBACK_TIMING_H_

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>

namespace tuomeng {

// Single WASAPI producer, single microphone consumer. Times are in 48 kHz
// samples on the performance-counter clock. Slots contain render audio only.
// No blocking, heap allocation, OS calls or copying of microphone samples.
class PlaybackTimeline {
 public:
  using Block = std::array<float, 480>;

  // Coalesce adjacent packets on the render clock. A real pause in the
  // mixer leaves a hole in the timeline, not a shortened Bluetooth delay.
  void Begin(int64_t timestamp, int rate, bool discontinuity) {
    if (rate != rate_ && rate != 48000) BuildKernel(rate);
    if (!started_ || rate_ != rate || timestamp - write_at_ > 960 ||
        timestamp - write_at_ < -960 ||
        (discontinuity && std::abs(timestamp - write_at_) > 96)) {
      write_at_ = timestamp;
      phase_ = 0;
      fresh_ = true;
    }
    // Keep the sample clock continuous. Translate it back to the shared
    // performance clock when reading, without inserting a gap every packet.
    packet_offset_ = timestamp - write_at_;
    rate_ = rate;
    started_ = true;
  }

  void Sample(float value) {
    if (!std::isfinite(value)) value = 0.0f;
    if (fresh_) {
      history_.fill(value);
      fresh_ = false;
    }
    cursor_ = (cursor_ + 1) % kTaps;
    history_[cursor_] = value;
    // Fractional source position is carried between packets. 44.1 kHz and
    // non-integral packet sizes do not accumulate a timing error.
    while (phase_ < 48000) {
      float sample = value;
      if (rate_ != 48000) {
        sample = 0.f;
        const auto& taps = kernel_[phase_ * kPhases / 48000];
        for (int j = 0; j < kTaps; ++j)
          sample += taps[j] * history_[(cursor_ + kTaps - j) % kTaps];
      }
      if (current_.count == 0) {
        current_.first = write_at_;
        current_.offset = packet_offset_;
      }
      current_.data[current_.count++] = sample;
      ++write_at_;
      if (current_.count == kChunk) End();
      phase_ += rate_;
    }
    phase_ -= 48000;
  }

  void End() {
    if (!current_.count) return;
    const unsigned index = write_.load(std::memory_order_relaxed);
    if (index - read_.load(std::memory_order_acquire) < kSlots) {
      slots_[index % kSlots] = current_;
      write_.store(index + 1, std::memory_order_release);
    }
    // After a capture stall, drop excess render data instead of blocking.
    current_.count = 0;
  }

  // Never delay the microphone. Leave a small margin *in the past* on the
  // render side to absorb scheduling jitter, then advance at capture pace.
  // Reset to the wall clock when the capture stream has been interrupted.
  struct Coverage {
    int samples = 0;
    bool adjusted = false;
  };
  Coverage Read(int64_t now, int margin_ms, Block& out) {
    auto index = read_.load(std::memory_order_relaxed);
    const auto end = write_.load(std::memory_order_acquire);
    int64_t target = now - 48 * margin_ms;
    bool fresh = false;
    int64_t frontier = 0;
    if (index != end) {
      // The producer cannot reuse these slots until read_ is released.
      const auto& last = slots_[(end - 1) % kSlots];
      target -= last.offset;
      frontier = last.first + last.count;
      fresh = end != seen_ && std::abs(frontier - target) <= 1440;
    }
    seen_ = end;
    const auto expected = next_;
    // A 30 ms dead zone exceeds BOTH render margins. Even a few ppm of
    // drift could previously leave us reading future samples for minutes.
    // Ignore ordinary callback jitter, bound accumulated error to 3 ms.
    if (!reading_ || std::abs(target - next_) > 480) {
      next_ = target;
    } else {
      next_ = std::clamp(next_, target - 144, target + 144);
    }
    // Only follow newly delivered packets. Never keep replaying the tail
    // when playback pauses or the capture worker has stalled.
    if (fresh && next_ > frontier) next_ = frontier;
    Coverage coverage{0, reading_ && expected != next_};
    reading_ = true;
    const auto first = next_ - 480;
    out.fill(0.0f);
    while (index != end) {
      const auto& part = slots_[index % kSlots];
      if (part.first >= next_) break;
      const auto finish = part.first + part.count;
      const auto from = std::max(part.first, first);
      const auto to = std::min(finish, next_);
      if (from < to) {
        coverage.samples += static_cast<int>(to - from);
        std::copy_n(part.data.data() + (from - part.first), to - from,
                    out.data() + (from - first));
      }
      if (finish > next_) break;
      ++index;
    }
    read_.store(index, std::memory_order_release);
    next_ += 480;
    coverage.samples = std::min(480, coverage.samples);
    return coverage;
  }

 private:
  static constexpr unsigned kSlots = 64;
  static constexpr int kChunk = 240;
  static_assert(std::atomic<unsigned>::is_always_lock_free);
  struct Packet {
    std::array<float, kChunk> data{};
    int count = 0;
    int64_t first = 0;
    int64_t offset = 0;
  };
  std::array<Packet, kSlots> slots_{};
  std::atomic<unsigned> write_{0};
  std::atomic<unsigned> read_{0};
  Packet current_;
  unsigned seen_ = 0;
  int64_t packet_offset_ = 0;
  int64_t write_at_ = 0;
  int64_t next_ = 0;
  int phase_ = 0;
  int rate_ = 0;
  // A short, causal Blackman-windowed sinc. The render thread creates this
  // table only on a format change. AEC measures the constant group delay.
  static constexpr int kTaps = 128, kPhases = 64;
  std::array<std::array<float, kTaps>, kPhases> kernel_{};
  std::array<float, kTaps> history_{};
  int cursor_ = 0;
  void BuildKernel(int rate) {
    constexpr double pi = 3.141592653589793;
    const double cutoff = 0.447 * std::min(1., 48000. / rate);
    for (int p = 0; p < kPhases; ++p) {
      auto& taps = kernel_[p];
      double sum = 0;
      for (int i = 0; i < kTaps; ++i) {
        const double x = i - kTaps / 2 + static_cast<double>(p) / kPhases;
        const double sinc = x == 0 ? 2 * cutoff :
            std::sin(2 * pi * cutoff * x) / (pi * x);
        const double a = 2 * pi * i / (kTaps - 1);
        taps[i] = static_cast<float>(sinc * (.42 - .5 * std::cos(a) + .08 * std::cos(2 * a)));
        sum += taps[i];
      }
      for (auto& tap : taps) tap = static_cast<float>(tap / sum);
    }
  }
  bool started_ = false;
  bool reading_ = false;
  bool fresh_ = true;
};

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_TIMING_H_
