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
}  // namespace

int main() {
  const auto start = std::chrono::steady_clock::now();
  Simulate(48000, 31, true);
  Simulate(44100, 235, true);
  Simulate(96000, 742, true);
  Simulate(44100, 319, true, 0.18f);
  Simulate(48000, 250, true, 0.55f, true);
  Simulate(32000, 450, false);
  PlaybackFilter empty;
  AnalysisFrame mic{};
  mic.fill(0.2f);
  for (int i = 0; i < 100; ++i) {
    for (int j = 0; j < 40; ++j) empty.Reference(0.0f);
    assert(empty.Analyze(mic) == 1.0f);
  }
  const auto duration = std::chrono::steady_clock::now() - start;
  std::printf("21 s synthetic signal processed in %.3f s\n",
              std::chrono::duration<double>(duration).count());
}
