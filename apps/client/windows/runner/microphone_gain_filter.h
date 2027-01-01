#ifndef RUNNER_MICROPHONE_GAIN_FILTER_H_
#define RUNNER_MICROPHONE_GAIN_FILTER_H_

#include <algorithm>
#include <atomic>
#include <cmath>

namespace tuomeng {

// WASAPI downmixes to mono PCM16 before the capture processor.
class MicrophoneGainFilter {
 public:
  static constexpr bool Valid(int percent) {
    return percent >= 0 && percent <= 200;
  }

  // Called from the platform thread. Never open or unmute an audio device.
  bool Set(int percent) {
    if (!Valid(percent)) return false;
    percent_.store(percent);
    return true;
  }

  // Initialize, Reset and Process are serialized by WebRTC. Only these
  // methods touch the ramp state. No allocations, locks or calls to Dart.
  void Initialize(int channels) {
    channels_.store(channels);
    Reset();
  }

  void Reset() { previous_ = -1.0f; release_ = 2.0f; }

  void Process(int frames, int capacity, float* samples, bool far_only = false) {
    if (channels_.load() <= 0 || samples == nullptr || frames <= 0 ||
        frames > capacity) {
      return;
    }
    const int configured = percent_.load();
    // Never re-amplify a positively identified echo tail. The saved user
    // setting still applies to near speech and simultaneous conversation.
    const int percent = far_only && configured > 100 ? 100 : configured;
    if (percent == 100) {
      previous_ = 1.0f;
      return;
    }
    if (percent == 0) {
      for (int i = 0; i < frames; ++i) samples[i] = 0.0f;
      previous_ = 0.0f;
      return;
    }

    float target = static_cast<float>(percent) / 100.0f;
    float start = previous_ < 0.0f ? target : previous_;
    // Reduce the whole block's gain when a peak would clip. Retain the
    // waveform rather than flattening individual loud samples.
    if (start > 1.0f || target > 1.0f) {
      float peak = 0.0f;
      for (int i = 0; i < frames; ++i) {
        const float value = std::fabs(samples[i]);
        if (value > peak) peak = value;
      }
      // Attack before the peak, then recover at most 0.6 dB per 10 ms.
      // This prevents 50 Hz pumping on alternating loud and quiet blocks.
      const float ceiling = peak > 16300.f ? 32600.f / peak : 2.f;
      release_ = std::min(release_ * 1.07152f, ceiling);
      if (target > release_) target = release_;
      if (start > release_) start = release_;
    }
    const float step = (target - start) / static_cast<float>(frames);
    for (int i = 0; i < frames; ++i) {
      const float gain = start + step * static_cast<float>(i + 1);
      const float value = samples[i] * gain;
      samples[i] = !std::isfinite(value) ? 0.0f
                   : value > 32767.0f    ? 32767.0f
                   : value < -32768.0f   ? -32768.0f
                                         : value;
    }
    previous_ = target;
  }

 private:
  static_assert(std::atomic<int>::is_always_lock_free);
  std::atomic<int> percent_{100};
  std::atomic<int> channels_{0};
  float previous_ = -1.0f;
  float release_ = 2.0f;
};

}  // namespace tuomeng

#endif  // RUNNER_MICROPHONE_GAIN_FILTER_H_
