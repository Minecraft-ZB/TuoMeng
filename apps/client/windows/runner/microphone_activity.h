#ifndef RUNNER_MICROPHONE_ACTIVITY_H_
#define RUNNER_MICROPHONE_ACTIVITY_H_

#include <atomic>
#include <cmath>
#include <cstdint>

namespace tuomeng {

// WebRTC passes 10ms mono blocks with signed PCM16 values stored as floats.
// Keep only the loudest block's RMS since the previous UI read. The callback
// must not allocate, wait for the platform thread, or retain microphone data.
class MicrophoneActivity {
 public:
  // Platform thread. Advance the epoch so an old callback cannot put a
  // reading from before a device/mute transition into the next window.
  void Enable(bool enabled) {
    epoch_ += 1u << 17;
    state_.store(epoch_ | (enabled ? kEnabled : 0u));
  }

  int Take() {
    const auto previous = state_.fetch_and(~kLevel);
    return static_cast<int>(previous & kLevel) - 1;
  }

  // WebRTC capture thread. No value (-1) is distinct from silence (0).
  bool Measure(int frames, int capacity, const float* samples) {
    auto previous = state_.load();
    if (!(previous & kEnabled) || !samples || frames <= 0 || frames > capacity)
      return false;
    double energy = 0;
    for (int i = 0; i < frames; ++i) {
      const double sample = samples[i];
      energy += sample * sample;
    }
    const double rms = std::sqrt(energy / frames);
    if (!std::isfinite(rms)) return false;
    const auto level = static_cast<uint32_t>(rms > 32767 ? 32767 : rms) + 1u;
    if (level > (previous & kLevel))
      state_.compare_exchange_strong(previous, (previous & ~kLevel) | level);
    return rms >= 459.0;
  }

 private:
  static_assert(std::atomic<uint32_t>::is_always_lock_free);
  static constexpr uint32_t kEnabled = 1u << 16;
  static constexpr uint32_t kLevel = 0xffffu;
  uint32_t epoch_ = 0;
  std::atomic<uint32_t> state_{0};
};

}  // namespace tuomeng

#endif  // RUNNER_MICROPHONE_ACTIVITY_H_
