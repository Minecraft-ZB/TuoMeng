// Integrated WASAPI packet schedule -> adaptive processor -> diagnostics.
// No system audio. The same timeline and Process() run in the live callback.
#include "../../apps/client/windows/runner/playback_pipeline.h"
#include "../../apps/client/windows/runner/echo_test_audio.h"
#include "../../apps/client/windows/runner/echo_trace.h"
#ifdef _WIN32
#include "../../apps/client/windows/runner/playback_suppression.h"
#include "../../apps/client/windows/runner/echo_test.h"
#include <string>
#ifdef TM_TEST_VOICE
namespace tuomeng::selftest { bool TestPrompt(); }
#endif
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
      // Only a transition within an uninterrupted stream may span the
      // finite impulse response. A reset must not blend stale samples.
      const bool transition = expected != 0 && b != 2 && b != 110 &&
          rate != 48000 && j * rate < 128 * 48000;
      if (transition) {
        assert(block[j] >= expected - 1.15f && block[j] <= expected + .15f);
      } else {
        assert(std::abs(block[j] - expected) < 0.001f);
      }
    }
  }
  // A long capture stall must not replay a stale packet.
  t.Read(base + 480 * 1000, 20, block);
  for (float x : block) assert(x == 0.0f);
}

void Drift(int margin, int sign) {
  PlaybackTimeline t;
  PlaybackTimeline::Block block;
  int64_t written = 0;
  int missed = 0, corrections = 0;
  for (int i = 1; i <= 16000; ++i) {
    // Accelerate relative drift; one render packet every 10 ms + 5 ms lag.
    const int64_t now = i * 480 + sign * i / 4;
    while (written + 480 + 240 <= now) {
      t.Begin(written, 48000, false);
      for (int j = 0; j < 480; ++j) t.Sample(.04f);
      t.End();
      written += 480;
    }
    const auto status = t.Read(now, margin, block);
    if (i > 5 && status.samples < 360) ++missed;
    if (status.adjusted) ++corrections;
  }
  assert(missed < 16 && corrections > 0);
  // A valid silent stream is distinguishable from a stopped mixer.
  for (int i = 0; i < 10; ++i) {
    t.Begin(written, 48000, false);
    for (int j = 0; j < 480; ++j) t.Sample(0.f);
    t.End();
    written += 480;
    const auto status = t.Read(written, margin, block);
    if (i >= 5) {
      assert(status.samples == 480);
      for (auto x : block) assert(x == 0);
    }
  }
  assert(t.Read(written + 10000, margin, block).samples == 0);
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
void DiagnosticFrames() {
  using tuomeng::EchoTrace;
  auto tap = std::make_unique<EchoTrace>();
  EchoTrace::Chunk result;
  PlaybackTimeline::Block render;
  render.fill(0.1f);
  std::array<int16_t, 480> input{}, output{};
  input.fill(-3000);
  uint64_t now = 100;
  auto add = [&](int count, int input_id = 5) {
    while (count--) {
      now += 10;
      tap->Push(now, input_id, 23, render.data(), input.data(), output.data(),
                480, true, 510, 20, 100, false);
    }
  };
  add(100);
  assert(!tap->Take(now, result));
  tap->Set(true, now);
  add(99);
  tap->Discard(5);
  add(1);
  assert(!tap->Take(now, result));
  add(99, 6);
  assert(!tap->Take(now, result));
  add(1, 6);
  assert(tap->Take(now, result));
  assert(result.capture == 6 && result.delay == 510 && result.used == 100);
  for (auto bits : result.flags) assert(bits == 15);
  for (int j = 0; j < 24000; j += 3) {
    assert(result.bytes[j] >= 128 && result.bytes[j] != 255);
    assert(result.bytes[j + 1] < 128 && result.bytes[j + 2] == 255);
  }
  add(401);
  assert(tap->Take(now, result) && now - result.start <= 3000);
  tap->Set(false, now);
  assert(!tap->Take(now, result));
  tap->Set(true, now);
  add(451);
  assert(!tap->Take(now, result) && !tap->active());
}
void LocalReplay() {
  using namespace tuomeng::selftest;
  Clip prompt(kFrames), dry(kFrames), wet(kFrames);
  // Some Windows voices take over six seconds. A marker near the end
  // must be heard before the tail, not truncated after four seconds.
  Clip slow(24000 * 7);
  slow[24000 * 6] = 500;
  assert(PlacePhrase(prompt, 5 * kRate, slow));
  assert(prompt[5 * kRate + (4 * kRate * 6 + 3) / 7] > 8000);
  assert(std::all_of(prompt.begin() + 9 * kRate, prompt.end(),
                     [](int16_t v) { return v == 0; }));
  std::fill(prompt.begin(), prompt.end(), int16_t{0});
  auto pipeline = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  const auto silence = Compare(prompt, dry, wet, *pipeline);
  assert(silence.quiet && silence.reduction == -1 && wet == dry);
  std::mt19937 gen(90210);
  std::uniform_int_distribution<int> noise(-3000, 3000);
  constexpr int lag = 312 * 48;
  int v = 0;
  double local_energy = 0;
  std::vector<double> near_voice(kFrames);
  for (int i = 0; i < kFrames; ++i) {
    v = v * 3 / 4 + noise(gen);
    prompt[i] = static_cast<int16_t>(v);
    const int local = i >= 5 * kRate ? noise(gen) : 0;
    near_voice[i] = local;
    local_energy += local * local;
    dry[i] = static_cast<int16_t>(local + (i >= lag ? prompt[i - lag] / 3 : 0));
  }
  const auto original = dry;
  pipeline = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  const auto result = Compare(prompt, dry, wet, *pipeline);
  assert(dry == original && !result.quiet && !result.clipped);
  double retained = 0;
  for (int i = 5 * kRate; i < kFrames; ++i) retained += near_voice[i] * wet[i];
  std::printf("Local replay, solo %d dB, near speech component %.3f\n",
              result.reduction, retained / local_energy);
  assert(result.reduction >= 6 && retained / local_energy > 0.90);
  assert(result.matched_ms >= 200 && result.delay_ms >= 0);
  // A speaker with reversed polarity and a long delay must be recognized
  // independently of the linear canceller. No user audio in this fixture.
  auto guard = std::make_unique<tuomeng::RoomEchoGuard>();
  int found = 0;
  for (int offset = 0; offset < 4 * kRate; offset += 480) {
    PlaybackTimeline::Block input{}, sound{};
    for (int j = 0; j < 480; ++j) {
      const int i = offset + j;
      sound[j] = prompt[i] / 32768.0f;
      if (i >= lag + 173) {
        input[j] = -0.32f * prompt[i - lag] + 0.12f * prompt[i - lag - 173];
      }
    }
    const auto check = guard->Inspect(sound, input.data(), 480, true);
    if (check.gain < 0.1f && std::abs(check.delay - 312) < 3) ++found;
  }
  assert(found > 260);
  dry[1200] = 32767;
  pipeline = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  const auto clipped = Compare(prompt, dry, wet, *pipeline);
  assert(clipped.clipped && clipped.reduction == -1);
}
}  // namespace

int main() {
  DiagnosticFrames();
  LocalReplay();
  for (int sign : {-1, 1}) for (int margin : {8, 20}) Drift(margin, sign);
#ifdef _WIN32
  assert(!tuomeng::selftest::Start("", "", "auto"));
#ifdef TM_TEST_VOICE
  std::puts(tuomeng::selftest::TestPrompt() ? "Local speech in memory: OK" :
            "Local speech in memory: no usable Windows voice");
#endif
  assert(!tuomeng::selftest::Play(false));
  assert(std::string(tuomeng::selftest::Read().state) == "idle");
  tuomeng::selftest::Stop(true);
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
