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
    if (!started_ || rate_ != rate || timestamp - write_at_ > 960 ||
        timestamp - write_at_ < -960 ||
        (discontinuity && std::abs(timestamp - write_at_) > 96)) {
      write_at_ = timestamp;
      phase_ = 0;
      fresh_ = true;
    }
    rate_ = rate;
    started_ = true;
  }

  void Sample(float value) {
    if (!std::isfinite(value)) value = 0.0f;
    if (fresh_) {
      previous_ = value;
      fresh_ = false;
    }
    // Fractional source position is carried between packets. 44.1 kHz and
    // non-integral packet sizes do not accumulate a timing error.
    while (phase_ < 48000) {
      const float sample = rate_ == 48000 ? value :
          previous_ + (value - previous_) * (static_cast<float>(phase_) / 48000.0f);
      if (current_.count == 0) current_.first = write_at_;
      current_.data[current_.count++] = sample;
      ++write_at_;
      if (current_.count == kChunk) End();
      phase_ += rate_;
    }
    phase_ -= 48000;
    previous_ = value;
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
  void Read(int64_t now, int margin_ms, Block& out) {
    const int64_t target = now - 48 * margin_ms;
    if (!reading_ || std::abs(target - next_) > 1440) {
      next_ = target;
      reading_ = true;
    }
    const auto first = next_ - 480;
    out.fill(0.0f);
    auto index = read_.load(std::memory_order_relaxed);
    const auto end = write_.load(std::memory_order_acquire);
    while (index != end) {
      const auto& part = slots_[index % kSlots];
      if (part.first >= next_) break;
      const auto finish = part.first + part.count;
      const auto from = std::max(part.first, first);
      const auto to = std::min(finish, next_);
      if (from < to) {
        std::copy_n(part.data.data() + (from - part.first), to - from,
                    out.data() + (from - first));
      }
      if (finish > next_) break;
      ++index;
    }
    read_.store(index, std::memory_order_release);
    next_ += 480;
  }

 private:
  static constexpr unsigned kSlots = 64;
  static constexpr int kChunk = 240;
  static_assert(std::atomic<unsigned>::is_always_lock_free);
  struct Packet {
    std::array<float, kChunk> data{};
    int count = 0;
    int64_t first = 0;
  };
  std::array<Packet, kSlots> slots_{};
  std::atomic<unsigned> write_{0};
  std::atomic<unsigned> read_{0};
  Packet current_;
  int64_t write_at_ = 0;
  int64_t next_ = 0;
  int phase_ = 0;
  int rate_ = 0;
  float previous_ = 0.0f;
  bool started_ = false;
  bool reading_ = false;
  bool fresh_ = true;
};

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_TIMING_H_
