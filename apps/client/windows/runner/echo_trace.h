#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <mutex>

namespace tuomeng {

// Temporary operator diagnostics. No device access, I/O or network callbacks.
// Only the existing live sender may supply frames. One second per block,
// interleaved 8 kHz mu-law (render as seen by AEC, raw mic, sent mic).
class EchoTrace {
 public:
  struct Chunk {
    std::array<uint8_t, 24000> bytes{};
    std::array<uint8_t, 100> flags{};
    uint64_t start = 0;
    int64_t capture = 0;
    uint64_t render = 0;
    int delay = -1;
    int margin = 0;
    int gain = 0;
    int seq = 0;
    int used = 0;
  };

  bool active() const { return enabled_.load(std::memory_order_acquire); }

  void Set(bool enabled, uint64_t now) {
    const std::lock_guard<std::mutex> lock(mutex_);
    Clear();
    serial_ = 0;
    until_ = enabled ? now + 4500 : 0;
    enabled_.store(enabled, std::memory_order_release);
  }

  void Discard(int64_t capture) {
    if (!active()) return;
    const std::unique_lock<std::mutex> lock(mutex_, std::try_to_lock);
    if (lock && capture == capture_) Clear();
  }

  // Never wait for a poll, never block the outgoing voice. Missing blocks
  // stay missing, rather than splicing different devices or mute epochs.
  void Push(uint64_t now, int64_t capture, uint64_t render, const float* ref,
            const int16_t* raw, const int16_t* sent, int covered,
            bool adjusted, int delay, int margin, int gain, bool repair) {
    if (!active()) return;
    const std::unique_lock<std::mutex> lock(mutex_, std::try_to_lock);
    if (!lock || !active()) return;
    if (now >= until_) {
      Clear();
      enabled_.store(false, std::memory_order_release);
      return;
    }
    if (capture != capture_ || render != render_ || now > last_ + 120) {
      Clear();
      capture_ = capture;
      render_ = render;
    }
    last_ = now;
    auto& block = blocks_[write_ % blocks_.size()];
    if (!block.used) {
      block.seq = ++serial_;
      block.start = now;
      block.capture = capture;
      block.render = render;
      block.margin = margin;
    }
    block.gain = gain;
    block.delay = delay;
    auto* dest = block.bytes.data() + block.used * 240;
    bool sound = false;
    for (int i = 0; i < 480; i += 6) {
      float speaker = 0;
      int mic = 0, output = 0;
      for (int j = i; j < i + 6; ++j) {
        speaker += ref[j];
        mic += raw[j];
        output += sent[j];
      }
      const int level = static_cast<int>(std::clamp(speaker / 6, -1.f, 1.f) * 32767);
      sound |= std::abs(level) >= 16;
      *dest++ = Encode(level);
      *dest++ = Encode(mic / 6);
      *dest++ = Encode(output / 6);
    }
    block.flags[block.used++] = static_cast<uint8_t>(
        (covered ? 1 : 0) | (covered == 480 ? 2 : 0) | (sound ? 4 : 0) |
        (adjusted ? 8 : 0) | (repair ? 16 : 0));
    if (block.used == 100) {
      ++write_;
      if (write_ - read_ >= blocks_.size()) {
        blocks_[read_ % blocks_.size()] = {};
        ++read_;
      }
    }
  }

  bool Take(uint64_t now, Chunk& result) {
    const std::lock_guard<std::mutex> lock(mutex_);
    if (!active() || now >= until_) {
      Clear();
      enabled_.store(false, std::memory_order_release);
      return false;
    }
    until_ = now + 4500;
    if (read_ == write_) return false;
    auto& block = blocks_[read_++ % blocks_.size()];
    result = block;
    block = {};
    return now >= result.start && now - result.start < 4000;
  }

 private:
  static uint8_t Encode(int value) {
    const int sample = std::min(std::abs(value), 32635) + 132;
    int exponent = 7;
    for (int mask = 0x4000; exponent > 0 && !(sample & mask); mask >>= 1)
      --exponent;
    const int mantissa = (sample >> (exponent + 3)) & 15;
    return static_cast<uint8_t>(~((value < 0 ? 128 : 0) | (exponent << 4) | mantissa));
  }
  void Clear() {
    if (write_ != read_ || blocks_[write_ % blocks_.size()].used) blocks_ = {};
    write_ = read_ = 0;
  }
  std::array<Chunk, 4> blocks_{};
  unsigned write_ = 0, read_ = 0;
  int serial_ = 0;
  int64_t capture_ = 0;
  uint64_t render_ = 0, until_ = 0, last_ = 0;
  std::mutex mutex_;
  std::atomic<bool> enabled_{false};
};

inline EchoTrace echo_trace;
}  // namespace tuomeng
