#ifndef RUNNER_MICROPHONE_GAIN_FILTER_H_
#define RUNNER_MICROPHONE_GAIN_FILTER_H_

#include <atomic>
#include <cmath>

namespace tuomeng {

// WebRTC m150 supplies 10 ms mono buffers in signed 16-bit PCM units, stored
// as floats. Its capture post-processor exposes only the first channel.
class MicrophoneGainFilter {
 public:
  static constexpr bool Valid(int percent) {
    return percent >= 0 && percent <= 200;
  }

  // Called from the platform thread. Never open or unmute an audio device.
  bool Set(int percent) {
    if (!Valid(percent)) return false;
    if (percent != 100 && channels_.load() > 1) return false;
    percent_.store(percent);
    return true;
  }

  // Initialize, Reset and Process are serialized by WebRTC. Only these
  // methods touch the ramp state. No allocations, locks or calls to Dart.
  void Initialize(int channels) {
    channels_.store(channels);
    Reset();
  }

  void Reset() { previous_ = -1.0f; }

  void Process(int frames, int capacity, float* samples, bool far_only = false) {
    if (channels_.load() != 1 || samples == nullptr || frames <= 0 ||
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
      if (peak > 16383.5f) {
        const float ceiling = 32767.0f / peak;
        if (target > ceiling) target = ceiling;
        if (start > ceiling) start = ceiling;
      }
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
};

}  // namespace tuomeng

#endif  // RUNNER_MICROPHONE_GAIN_FILTER_H_
