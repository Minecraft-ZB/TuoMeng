// Exercise the signal sent by the actual processor. Tests never access an
// audio device, recording, network connection, or application profile.
#include "../../apps/client/windows/runner/playback_pipeline.h"

// Replay the exact same regression scenarios through both the underlying
// linear canceller and the complete call / speaker-test processor.
struct FullPath {
  tuomeng::PlaybackPipeline pipeline;
  explicit FullPath(tuomeng::EchoMode mode) : pipeline(mode) {}
  int count = 0;
  int64_t tick = 1000000;
  bool overlap = false;
  void Reference(float x) {
    if (!count) pipeline.timeline.Begin(tick, 48000, false);
    pipeline.timeline.Sample(x);
    ++count;
  }
  void Process(float* samples, int frames) {
    pipeline.timeline.End();
    tick += 480;
    count = 0;
    const bool single = pipeline.Process(frames, samples, tick, tick / 48);
    overlap = !single && pipeline.recognized;
  }
  bool matched() const { return pipeline.recognized; }
  int delay_ms() const { return pipeline.delay.load(); }
  bool double_talk() const { return overlap; }
};

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <vector>

namespace {
using tuomeng::EchoCanceller;
using tuomeng::EchoMode;
constexpr int kFrames = 480;  // 10 ms render clock
constexpr int kBlocks = 800;
using Wave = std::vector<float>;

int failures = 0;
void Check(bool condition, const char* name, const char* reason) {
  if (condition) return;
  std::fprintf(stderr, "FAILED %s: %s\n", name, reason);
  ++failures;
}

// Pulses pass through two resonators with different pitches and formants for
// each talker. Vowel-like signals catch accidental matches that are rare with
// unrelated noise. Nothing is recorded or played back.
struct Voicing {
  explicit Voicing(uint32_t seed) : pitch(122.0f + static_cast<float>(seed % 98)) {}

  float Next(float white, int i) {
    phase += (pitch + 12.0 * std::sin(i / 6327.0) + 2.0 * white) / 48000.0;
    pulse *= 0.82f;
    if (phase >= 1.0) {
      phase -= 1.0;
      pulse = 1.0f;
    }
    const float x = pulse + white * 0.030f;
    const float y = (1.978f - (pitch - 120) * 0.00006f) * y1 - 0.981f * y2 + x;
    const float z = (1.939f - (pitch - 120) * 0.00035f) * z1 - 0.968f * z2 + x;
    y2 = y1;
    y1 = y;
    z2 = z1;
    z1 = z;
    return y * 0.012f + z * 0.022f + 0.025f * white;
  }

  float pitch;
  double phase = 0;
  float pulse = 0, y1 = 0, y2 = 0, z1 = 0, z2 = 0;
};

// Independent reproducible sources with syllable-scale level fluctuations.
Wave Source(uint32_t seed, bool voiced) {
  Wave signal(kBlocks * kFrames);
  Voicing voice(seed);
  float one = 0, two = 0, slow = 0;
  for (int i = 0; i < kBlocks * kFrames; ++i) {
    seed ^= seed << 13;
    seed ^= seed >> 17;
    seed ^= seed << 5;
    const float white = static_cast<float>(seed >> 8) / 8388608.0f - 1;
    const float input = voiced ? voice.Next(white, i) : white;
    one += 0.23f * (input - one);
    two += 0.43f * (one - two);
    slow += 0.025f * (two - slow);
    const double envelope = 0.68 + 0.22 * std::sin(i / 968.0) +
                            0.10 * std::sin(i / 2613.0);
    signal[i] = static_cast<float>((two - slow) * envelope);
  }
  return signal;
}

float Sample(const Wave& wave, double pos) {
  if (pos < 0 || pos >= static_cast<double>(wave.size() - 1)) return 0;
  const int index = static_cast<int>(pos);
  return wave[index] + static_cast<float>(pos - index) *
                           (wave[index + 1] - wave[index]);
}

struct Signal {
  double input = 0;
  double output = 0;
  void Add(double before, double after) {
    input += before * before;
    output += after * after;
  }
  double Ratio() const { return std::sqrt(output / input); }
};

// Joint least-squares projection onto both known source waveforms. Normalizing
// the total error against the ideal near-only output also catches distortion
// and decorrelated echo. A single gain on the mixture cannot pass both tests.
struct Overlap {
  double nn = 0, ee = 0, ne = 0, ny = 0, ey = 0, error = 0;
  void Add(double near, double echo, double out) {
    nn += near * near;
    ee += echo * echo;
    ne += near * echo;
    ny += near * out;
    ey += echo * out;
    error += (out - near) * (out - near);
  }
  double Near() const { return (ny * ee - ey * ne) / (nn * ee - ne * ne); }
  double Echo() const { return (ey * nn - ny * ne) / (nn * ee - ne * ne); }
  double Error() const { return std::sqrt(error / ee); }
};

struct Scenario {
  const char* name;
  EchoMode mode;
  int frames;
  double delay_ms;
  double ppm;
  int step_ms;
  float near_scale;
  bool voiced = false;
  bool overlap_from_start = false;
};

template<class Processor>
void Exercise(const Scenario& s) {
  auto engine = std::make_unique<Processor>(s.mode);
  auto render = Source(0x937d5b42, s.voiced);
  const auto local = Source(0x15f7a616, s.voiced);
  Wave room(render.size());
  float speaker = 0;
  for (int i = 0; i < static_cast<int>(render.size()); ++i) {
    const int t = i / 48;
    if ((t >= 1490 && t < 1710) || (t >= 2100 && t < 2300) ||
        (t >= 2770 && t < 2960)) {
      render[i] = 0;
    }
    // The microphone receives a different spectrum and several wall returns.
    speaker += 0.28f * (render[i] - speaker);
    room[i] = speaker;
  }
  Signal first, onset, single, recovered;
  Overlap both;
  std::array<float, kFrames> mic{}, echo{}, near{};
  std::array<double, kFrames> time{};
  std::array<double, kBlocks> micros{};
  int tracking = 0, overlap = 0;
  bool valid = true;
  double total = 0;
  for (int b = 0; b < kBlocks; ++b) {
    for (int i = 0; i < s.frames; ++i) {
      const double n = b * kFrames + static_cast<double>(i * kFrames) / s.frames;
      const double lag = s.delay_ms + (b >= 615 ? s.step_ms : 0);
      const double t = n * (1 - 1e-6 * s.ppm) - 48 * lag;
      time[i] = t / 48;
      echo[i] = 0.33f * (Sample(room, t) + 0.34f * Sample(room, t - 179) -
                         0.23f * Sample(room, t - 422) +
                         0.12f * Sample(room, t - 751));
      near[i] = (s.overlap_from_start || time[i] >= 3550) && time[i] < 5310
                    ? s.near_scale * Sample(local, n)
                    : 0;
      mic[i] = (near[i] + echo[i]) * 32768;
    }
    const auto before = std::chrono::steady_clock::now();
    for (int i = 0; i < kFrames; ++i) engine->Reference(render[b * kFrames + i]);
    engine->Process(mic.data(), s.frames);
    micros[b] = std::chrono::duration<double, std::micro>(
                    std::chrono::steady_clock::now() - before).count();
    total += micros[b];
    if (engine->matched() && std::abs(engine->delay_ms() - s.delay_ms) < 5 &&
        time[0] > 750 && time[0] < 1490) ++tracking;
    if (engine->double_talk() && time[0] >= 3550 && time[0] < 5310) ++overlap;
    for (int i = 0; i < s.frames; ++i) {
      const double out = mic[i] / 32768;
      valid &= std::isfinite(out) && std::abs(out) <= 1;
      const double t = time[i];
      const double residual = out - near[i];
      if (t >= 0 && t < 60) first.Add(echo[i], residual);
      if ((t >= 1710 && t < 1770) || (t >= 2300 && t < 2360) ||
          (t >= 2960 && t < 3020)) onset.Add(echo[i], residual);
      if (t >= 750 && t < 3550) single.Add(echo[i], residual);
      if (t >= (s.overlap_from_start ? 750 : 3550) && t < 5310)
        both.Add(near[i], echo[i], out);
      if (b >= 685) recovered.Add(echo[i], out);
    }
  }
  std::sort(micros.begin(), micros.end());
  std::printf("%s: cold 60ms=%.3f, restart 60ms=%.3f, echo RMS=%.3f, "
              "overlap echo=%.3f near=%.3f error/echo=%.3f, recovered=%.3f, "
              "delay=%dms lock=%d double=%d, mean/p99=%.0f/%.0fus\n",
              s.name, first.Ratio(), onset.Ratio(), single.Ratio(), both.Echo(),
              both.Near(), both.Error(), recovered.Ratio(), engine->delay_ms(),
              tracking, overlap, total / kBlocks, micros[kBlocks * 99 / 100]);
  Check(valid, s.name, "invalid capture samples");
  // Starting with two voices gives us no independent path yet. In that
  // case check preservation below, never count muting the mic as success.
  if (!s.overlap_from_start) {
    Check(first.Ratio() < 0.73, s.name, "lost early single-talker adaptation");
  }
  Check(tracking >= 30, s.name, "playback delay not tracked");
  Check(single.Ratio() < (s.overlap_from_start ? 0.65 : 0.30), s.name,
        "excessive residual after calibration");
  Check(onset.Ratio() < (s.overlap_from_start ? 0.65 : 0.30), s.name,
        "first syllable leaks after pauses");
  Check(overlap > 0, s.name, "no double-talk detection");
  Check(std::abs(both.Echo()) < 0.30, s.name, "far voice returned during overlap");
  Check(std::abs(both.Near() - 1) < 0.15, s.name, "near voice attenuated");
  Check(both.Error() < 0.65, s.name, "excessive distortion during overlap");
  Check(recovered.Ratio() < 0.30, s.name, "echo after adaptation");
  Check(std::abs(engine->delay_ms() - s.delay_ms - s.step_ms) < 5,
        s.name, "delay not reacquired");

  // The playback reference may continue after a speaker's physical volume
  // is turned down. No signal may appear on a silent mic, and a previously
  // learned model must quickly stop subtracting from unrelated local words.
  Signal changed;
  for (int b = 0; b < 210; ++b) {
    for (int i = 0; i < kFrames; ++i) engine->Reference(render[b * kFrames + i]);
    for (int i = 0; i < s.frames; ++i) {
      const double n = b * kFrames + static_cast<double>(i * kFrames) / s.frames;
      mic[i] = b < 10 ? 0.0f : Sample(local, n) * 12000;
    }
    const auto before = mic;
    engine->Process(mic.data(), s.frames);
    if (b < 10 && std::any_of(mic.begin(), mic.begin() + s.frames,
                             [](float x) { return x != 0; })) {
      Check(false, s.name, "playback present on silent microphone");
      break;
    }
    for (int i = 0; i < s.frames; ++i) changed.Add(before[i], mic[i] - before[i]);
  }
  std::printf("%s: speaker silenced, near-only error=%.4f\n", s.name, changed.Ratio());
  Check(changed.Ratio() < 0.20, s.name, "unexpected echo on near voice after silence");
}

template<class Processor>
void Unrelated(EchoMode mode, bool voiced = false,
               uint32_t render_seed = 0xaf2ddc89, uint32_t mic_seed = 0x243fde51) {
  const auto render = Source(render_seed, voiced);
  const auto local = Source(mic_seed, voiced);
  auto engine = std::make_unique<Processor>(mode);
  std::array<float, kFrames> mic{};
  Signal changed;
  int false_positives = 0;
  for (int b = 0; b < 350; ++b) {
    for (int i = 0; i < kFrames; ++i) {
      const int n = b * kFrames + i;
      engine->Reference(render[n]);
      // In headphones mode even a correlated mic signal must pass unchanged.
      mic[i] = (mode == EchoMode::headphones ? render[n] : local[n]) * 32768;
    }
    const auto before = mic;
    engine->Process(mic.data(), kFrames);
    if (engine->matched()) ++false_positives;
    for (int i = 0; i < kFrames; ++i) changed.Add(before[i], mic[i] - before[i]);
  }
  std::printf("control: headphones=%d voiced=%d false=%d/350 error=%.4f\n",
              mode == EchoMode::headphones, voiced, false_positives, changed.Ratio());
  Check(!false_positives, "control", "false echo indication");
  Check(mode == EchoMode::headphones ? changed.Ratio() == 0 : changed.Ratio() < 0.01,
        "control", "unrelated microphone audio changed");
}
}  // namespace

template<class Processor>
void Suite() {
  Exercise<Processor>({"BT", EchoMode::bluetooth, 480, 273.38, 0, 0, 0.36f});
  Exercise<Processor>({"BT vowels", EchoMode::bluetooth, 480, 273.38, 0, 0, 0.36f, true});
  Exercise<Processor>({"BT both at startup", EchoMode::bluetooth, 480, 273.38, 0, 0,
            0.36f, false, true});
  Exercise<Processor>({"BT quiet near", EchoMode::bluetooth, 480, 681.61, 0, 0, 0.15f});
  Exercise<Processor>({"BT clock drift", EchoMode::bluetooth, 480, 187.73, 65, 82, 0.33f});
  Exercise<Processor>({"32 kHz", EchoMode::bluetooth, 320, 319.44, 0, 0, 0.34f});
  Exercise<Processor>({"16 kHz", EchoMode::speaker, 160, 47.18, 0, 0, 0.34f});
  Unrelated<Processor>(EchoMode::bluetooth);
  Unrelated<Processor>(EchoMode::bluetooth, true);
  // Independent 159 Hz and 157 Hz vowels. Their first few periods look alike.
  Unrelated<Processor>(EchoMode::bluetooth, true, 0xaf2dff59, 0x243fb581);
  Unrelated<Processor>(EchoMode::headphones);
}

int main() {
  Suite<EchoCanceller>();
  Suite<FullPath>();
  return failures ? EXIT_FAILURE : EXIT_SUCCESS;
}
