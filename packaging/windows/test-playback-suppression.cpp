#include "../../apps/client/windows/runner/playback_filter.h"

#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <random>
#include <vector>

namespace {
using tuomeng::AnalysisFrame;
using tuomeng::AnalysisSampler;
using tuomeng::PlaybackFilter;

constexpr int kRate = 48000;
constexpr int kBlocks = 350;

// Deterministic, speech-band, time-varying synthetic test data. Nothing is
// read from the system mixer, microphone or any audio file.
std::vector<float> Generate(unsigned seed) {
  std::mt19937 generator(seed);
  std::uniform_real_distribution<float> random(-0.35f, 0.35f);
  std::vector<float> wave(kBlocks * 480 + 2);
  float last = 0.0f;
  for (auto& x : wave) {
    last = last * 0.85f + random(generator);
    x = last * 0.4f;
  }
  return wave;
}

void Simulate(int rate, int delay_ms, bool related, float near_level = 0.55f,
              bool jitter = false) {
  const auto ref = Generate(37);
  const auto near = Generate(439);
  const int delay = delay_ms * 48;
  PlaybackFilter filter;
  AnalysisSampler render;
  float echo = 0.0f;
  float speech = 0.0f;
  int count = 0;
  for (int b = 0; b < kBlocks; ++b) {
    const int samples = rate / 100;
    int produced = 0;
    for (int i = 0; i < samples; ++i) {
      const double index = static_cast<double>(i) * kRate / rate;
      const auto which = static_cast<int>(index);
      const float fraction = static_cast<float>(index - which);
      const int n = b * 480 + which;
      render.Push(ref[n] * (1.0f - fraction) + ref[n + 1] * fraction, rate,
                  [&](float x) {
                    filter.Reference(x);
                    ++produced;
                  });
    }
    assert(produced == 40);
    AnalysisSampler capture;
    AnalysisFrame block{};
    int used = 0;
    for (int i = 0; i < 480; ++i) {
      const int n = b * 480 + i;
      const int index = n - delay - (jitter && (b / 58) % 2 ? 381 : 0);
      float x = 0.0f;
      if (related && index >= 260) {
        x = 0.32f * ref[index] - 0.08f * ref[index - 259] +
            0.04f * ref[index - 105];
      }
      if (!related || b >= 240) x += near_level * near[n];
      capture.Push(x * 32768.0f, kRate, [&](float y) { block[used++] = y; });
    }
    assert(used == 40);
    const float gain = filter.Analyze(block);
    assert(std::isfinite(gain) && gain > 0.0f && gain <= 1.0f);
    if (b >= 120 && b < 240) echo += gain;
    if (b >= 242) {
      speech += gain;
      ++count;
    }
  }
  echo /= 120.0f;
  speech /= static_cast<float>(count);
  std::printf("rate=%d, lag=%d ms, related=%d, gain=%.3f, near=%.3f\n",
              rate, delay_ms, related, echo, speech);
  assert(related ? echo < (jitter ? 0.35f : 0.24f) : echo > 0.99f);
  assert(speech > 0.96f);
}

// A short speaker impulse response with multiple wall reflections and a
// bandwidth-limited transducer. End the test with quiet overlapping speech.
void RoomEcho(int delay_ms, bool pauses, bool overlapping_start = false) {
  auto source = Generate(883);
  const auto near = Generate(143);
  PlaybackFilter filter;
  AnalysisSampler render;
  float speaker = 0.0f;
  float previous_gain = 1.0f;
  double sent = 0.0, echo = 0.0, speech = 0.0, spoken = 0.0;
  for (int b = 0; b < kBlocks; ++b) {
    AnalysisSampler capture;
    AnalysisFrame block{};
    int used = 0;
    double level = 0.0;
    const bool gap = pauses && b % 57 >= 36;
    if (gap) {
      filter.AdvanceIdle((b % 57 - 35) * 10);
      render = AnalysisSampler{};
    }
    for (int i = 0; i < 480; ++i) {
      const int n = b * 480 + i;
      if (gap) {
        source[n] = 0.0f;
      } else {
        render.Push(source[n], kRate, [&](float x) { filter.Reference(x); });
      }
      const int t = n - delay_ms * 48;
      const float far = t < 900 ? 0.0f :
          source[t] + 0.56f * source[t - 175] - 0.43f * source[t - 386] +
          0.26f * source[t - 584] - 0.17f * source[t - 890];
      speaker += 0.15f * (far - speaker);
      const float x = 0.32f * speaker;
      level += x * x;
      const float voice = b >= 240 || overlapping_start ? 0.16f * near[n] : 0.0f;
      capture.Push((x + voice) * 32768.0f, kRate,
                   [&](float y) { block[used++] = y; });
    }
    assert(used == 40);
    if (b >= 115 && b < 240) {
      sent += level * previous_gain * previous_gain;
      echo += level;
    }
    if (b >= 243) {
      speech += previous_gain;
      ++spoken;
    }
    // A mic callback sees only decisions from previously captured frames.
    previous_gain = filter.Analyze(block);
  }
  const double rms = std::sqrt(sent / echo);
  std::printf("speaker + reflections, lag=%d ms, pauses=%d, overlap from start=%d, "
              "gain RMS=%.3f, near gain=%.3f\n",
              delay_ms, pauses, overlapping_start, rms, speech / spoken);
  if (overlapping_start) {
    assert(rms > 0.95);
  } else {
    assert(rms < (pauses ? 0.49 : 0.30));
  }
  assert(speech / spoken > 0.96);
}
}  // namespace

int main() {
  const auto start = std::chrono::steady_clock::now();
  Simulate(48000, 31, true);
  Simulate(44100, 235, true);
  Simulate(96000, 742, true);
  Simulate(44100, 319, true, 0.18f);
  Simulate(48000, 250, true, 0.55f, true);
  Simulate(32000, 450, false);
  RoomEcho(295, false);
  RoomEcho(765, true);
  RoomEcho(180, false, true);
  PlaybackFilter empty;
  AnalysisFrame mic{};
  mic.fill(0.2f);
  for (int i = 0; i < 100; ++i) {
    for (int j = 0; j < 40; ++j) empty.Reference(0.0f);
    assert(empty.Analyze(mic) == 1.0f);
  }
  const auto duration = std::chrono::steady_clock::now() - start;
  std::printf("31.5 s synthetic signal processed in %.3f s\n",
              std::chrono::duration<double>(duration).count());
}
