// Integrated WASAPI packet schedule -> adaptive processor -> diagnostics.
// No system audio. The same timeline and Process() run in the live callback.
#include "../../apps/client/windows/runner/playback_pipeline.h"
#ifdef _WIN32
#include "../../apps/client/windows/runner/playback_suppression.h"
#include <string>
#endif

#include <cassert>
#include <cstdio>
#include <memory>
#include <random>
#include <vector>

namespace {
using tuomeng::EchoMode;
using tuomeng::PlaybackPipeline;
using tuomeng::PlaybackTimeline;

void Timeline(int rate) {
  PlaybackTimeline t;
  PlaybackTimeline::Block block;
  constexpr int64_t base = 981234561234;
  for (int b = 0; b < 410; ++b) {
    const bool pause = b >= 53 && b < 108;
    if (!pause) {
      const int n = rate / 100;
      const float v = static_cast<float>(b + 1);
      t.Begin(base + b * 480, rate, b == 108);
      for (int i = 0; i < n; ++i) {
        t.Sample(v);
        if (i == n / 3) t.End();
      }
      t.End();
    }
    // Capture is occasionally scheduled a few milliseconds late or early.
    t.Read(base + (b + 1) * 480 + (b % 4) * 36, 20, block);
    const float expected = b < 2 || (b >= 55 && b < 110)
        ? 0.0f : static_cast<float>(b - 1);
    for (int j = 0; j < 480; ++j) {
      // Linear interpolation spans one source sample (three render ticks
      // at 16 kHz). Neither startup nor a real gap blends in old samples.
      const float tail = expected != 0 && b != 2 && b != 110 && rate != 48000 ?
          std::max(0.0f, 1.0f - static_cast<float>(j * rate) / 48000.0f) : 0.0f;
      assert(std::abs(block[j] - (expected - tail)) < 0.001f);
    }
  }
  // A long capture stall must not replay a stale packet.
  t.Read(base + 480 * 1000, 20, block);
  for (float x : block) assert(x == 0.0f);
}

void Integrated(int rate, int lag_ms, EchoMode mode) {
  auto pipeline = std::make_unique<PlaybackPipeline>(mode);
  constexpr int blocks = 620;
  std::vector<float> reference(blocks * 480);
  std::mt19937 generator(9227);
  std::uniform_real_distribution<float> random(-0.16f, 0.16f);
  float value = 0;
  auto idle = [](int b) { return b >= 170 && b < 197; };
  for (int i = 0; i < blocks * 480; ++i) {
    value = 0.88f * value + random(generator) * 0.45f;
    reference[i] = idle(i / 480) ? 0.0f : value;
  }
  constexpr int64_t base = 56123126812;
  double sent = 0, total = 0;
  int confirmed = 0;
  for (int b = 0; b < blocks; ++b) {
    if (!idle(b)) {
      pipeline->timeline.Begin(base + b * 480, rate, b == 197);
      for (int i = 0; i < rate / 100; ++i) {
        const double index = b * 480 + static_cast<double>(i) * 48000 / rate;
        const int j = static_cast<int>(index);
        const float phase = static_cast<float>(index - j);
        const float right = reference[std::min(j + 1, blocks * 480 - 1)];
        pipeline->timeline.Sample(reference[j] + phase * (right - reference[j]));
      }
      pipeline->timeline.End();
    }
    PlaybackTimeline::Block mic{};
    const bool score = b > 110;
    for (int i = 0; i < 480; ++i) {
      const int x = b * 480 + i - lag_ms * 48;
      if (x >= 276) mic[i] = (reference[x] + 0.23f * reference[x - 276]) * 3290;
      if (score) total += mic[i] * mic[i];
    }
    if (pipeline->Process(480, mic.data(), base + (b + 1) * 480 + (b % 5) * 20,
                          3000 + b * 10)) ++confirmed;
    if (score) {
      for (float x : mic) sent += x * x;
    }
  }
  const double rms = std::sqrt(sent / total);
  std::printf("timeline %d Hz, lag %d ms, residual %.3f, observed %d ms, %d dB\n",
              rate, lag_ms, rms, pipeline->delay.load(), pipeline->reduction.load());
  assert(rms < 0.35 && confirmed > 230);
  assert(std::abs(pipeline->delay.load() - lag_ms) <= 3);
  assert(pipeline->reduction.load() > 5);
  assert(pipeline->match.load() > 8800);
  // Reopening a different device must discard all learned audio and metrics.
  pipeline = std::make_unique<PlaybackPipeline>(mode);
  assert(pipeline->delay.load() == -1 && pipeline->match.load() == 0);
  assert(pipeline->last_sound.load() == 0 && pipeline->reduction.load() == -1);
}
}  // namespace

int main() {
#ifdef _WIN32
  assert(std::string(tuomeng::ReadPlaybackInfo().state) == "off");
  assert(!tuomeng::ConfigurePlaybackSuppression(true, "", "unknown"));
  assert(tuomeng::ConfigurePlaybackSuppression(false, "", "auto"));
  assert(tuomeng::ReadPlaybackInfo().delay_ms == -1);
  tuomeng::StopPlaybackSuppression();
#endif
  for (int rate : {16000, 32000, 44100, 48000, 96000, 192000}) Timeline(rate);
  Integrated(44100, 287, EchoMode::bluetooth);
  Integrated(48000, 786, EchoMode::bluetooth);
  Integrated(96000, 37, EchoMode::speaker);
}
