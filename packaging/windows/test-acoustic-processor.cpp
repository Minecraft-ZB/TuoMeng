// No devices, network, audio files or user data. Link the actual 48 kHz
// production capture engine, not a mock, and check the output waveform.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>

#include "acoustic_pipeline.h"
#include "microphone_activity.h"
#include "microphone_gain_filter.h"

namespace {
using namespace tuomeng;
using Block = AcousticProcessor::Block;
constexpr int samples = 480;
// Includes the 48 kHz three-band analysis/synthesis, AEC3/NS lookahead,
// and one 10 ms overlap. Changing this must pass the independent cross-correlation test.
constexpr int latency = 1198;
struct Noise {
  unsigned value;
  float Next() {
    value = 1664525u * value + 1013904223u;
    return static_cast<float>(value >> 8) / 8388608.f - 1.f;
  }
};

void Require(bool ok, const char* message) {
  if (!ok) {
    std::fprintf(stderr, "Windows capture regression: %s\n", message);
    std::exit(2);
  }
}
void VerifySettings() {
  for (int flags = 0; flags <= AcousticProcessor::kAll; ++flags) {
    AcousticProcessor processor(flags);
    Require(processor.Applied() == flags, "incorrect APM settings");
    Block silence{}, input{};
    Noise white{6771};
    std::vector<float> original, actual;
    for (int frame = 0; frame < 50; frame++) {
      for (float& v : input) {
        v = white.Next() * 6800;
        original.push_back(v);
      }
      Require(processor.Process(silence, input.data()), "APM initial capture");
      for (float v : input) {
        Require(std::isfinite(v), "invalid PCM");
        actual.push_back(v);
      }
    }
    if (flags != AcousticProcessor::kAll) continue;
    int offset = -1;
    double largest = 0;
    for (int shift = 0; shift < 2000; shift++) {
      double sum = 0;
      for (int j = 4000; j < 14000; j++) sum += actual[j + shift] * original[j];
      if (sum > largest) {
        largest = sum;
        offset = shift;
      }
    }
    Require(offset == latency, "unexpected APM processing delay");
  }
}

void VerifyDenoising() {
  // Toggle on one existing track. Compare steady white noise either side
  // of the switch so a silent or disconnected capture source cannot pass.
  AcousticProcessor processor(0);
  Noise noise{311};
  Block silence{}, input{};
  double power[3]{};
  for (int phase = 0; phase < 3; ++phase) {
    Require(AcousticProcessor::SetEnhancedNoiseSuppression(phase == 1),
            "RNNoise activation");
    for (int frame = 0; frame < 160; ++frame) {
      for (float& sample : input) sample = noise.Next() * 1000;
      Require(processor.Process(silence, input.data()), "RNNoise capture");
      if (frame < 60) continue;
      for (float sample : input) power[phase] += sample * sample;
    }
  }
  const auto attenuation = 10 * std::log10(power[0] / (power[1] + 1));
  std::printf("RNNoise steady-noise reduction %.1f dB\n", attenuation);
  Require(attenuation >= 6 && power[1] > 0 &&
              std::abs(1. - power[2] / power[0]) < .1,
          "RNNoise switch or bypass");
}

void VerifyLiveSwitch() {
  AcousticProcessor engine(AcousticProcessor::kAll);
  Block render{}, input{};
  Noise noise{8486};
  for (int step = 0; step < 500; ++step) {
    if (step == 150 || step == 350)
      Require(AcousticProcessor::SetLegacyEcho(step == 150), "live switch");
    for (float& v : render) v = noise.Next() * .08f;
    input.fill(0);
    Require(engine.Process(render, input.data()), "compatibility processing");
    for (float v : input)
      Require(std::isfinite(v) && std::abs(v) < 1.f, "render leaked into silence");
  }
}

struct Metrics {
  double echo = 1, local = 1, output = 1, cross = 0, local_out = 0,
         echo_out = 0;
  void Add(float e, float n, float y) {
    echo += e * e;
    local += n * n;
    output += y * y;
    cross += e * n;
    local_out += n * y;
    echo_out += e * y;
  }
  double Reduction() const { return 10 * std::log10(echo / output); }
  double Retention() const {
    return (local_out * echo - echo_out * cross) /
           (local * echo - cross * cross);
  }
  double ReturnLoss() const {
    return -20 *
           std::log10(1e-9 + std::abs((echo_out * local - local_out * cross) /
                                      (local * echo - cross * cross)));
  }
};

// Sweep speech-like broadband playback with dense, decaying room reflections.
// The independent near signal enters only after the room response.
void Room(int tail, int pause, int gain) {
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  MicrophoneGainFilter amp;
  amp.Initialize(1);
  Require(amp.Set(gain), "gain");
  MicrophoneActivity vad;
  vad.Enable(true);
  Noise source{9143}, noise{10837}, second{551973}, room{1337};
  const int gap = 400;
  const int lag = 32;
  const int resume = gap + pause * 100 + lag;
  const int start = resume + 180;
  const int end = start + 250;
  const int jump = end + 200;
  const int total = jump + 225;
  std::vector<float> far_audio(total * samples), spoken(total * samples),
      echo(total * samples);
  std::array<float, 128> ratios{};
  for (size_t i = 0; i < ratios.size(); i++)
    ratios[i] =
        room.Next() * .10f *
        std::exp(-6.908f * static_cast<float>(i) * 37.f / (tail * 48.f));
  float low = 0, previous = 0;
  int lit = 0, recovery = 0, run = 0, latched = 0;
  Metrics solo, restart, duet;
  for (int frame = 0; frame < total; frame++) {
    Block render{}, capture{};
    const int delay = frame < jump ? lag : lag + 12;
    for (int i = 0; i < samples; i++) {
      int t = frame * samples + i;
      float envelope = .74f + .24f * std::sin(.00039f * t);
      previous += .38f * (source.Next() - previous);
      float current = envelope * .54f * previous;
      render[i] = far_audio[t] =
          (frame >= gap && frame < gap + 100 * pause) ? 0 : current;
      int ref = t - delay * samples;
      float reflected = ref >= 0 ? far_audio[ref] : 0.f;
      if (ref >= 190)
        reflected += .32f * far_audio[ref - 96] - .23f * far_audio[ref - 190];
      if (ref >= 4900) {
        for (int k = 0; k < 128; k++)
          reflected += ratios[k] * far_audio[ref - 120 - k * 37];
      }
      low += .33f * (second.Next() - low);
      const bool talking = frame >= start && frame < end;
      float local = talking ? .17f * low : 0.f;
      spoken[t] = local * 32768.f;
      echo[t] = reflected * .43f * 32768.f;
      capture[i] = echo[t] + spoken[t] + noise.Next() * 21.f;
    }
    const bool far_only =
        pipe->ProcessBlock(480, capture.data(), render, 1000 + frame * 10);
    Require(pipe->valid, "APM lost a capture frame");
    amp.Process(samples, samples, capture.data(), far_only);
    const bool single = frame >= 180 && frame < gap;
    if (single && !far_only && vad.Measure(samples, samples, capture.data()))
      ++lit;
    if (frame == gap) latched = pipe->delay.load();
    if (frame == resume - 1)
      Require(latched > 0 && pipe->delay.load() > 0, "delay lost on silence");
    Metrics step;
    for (int i = 0; i < samples; i++) {
      int t = frame * samples + i - latency;
      if (t < 0) continue;
      Require(std::isfinite(capture[i]), "non-finite output");
      if (single) solo.Add(echo[t], 0, capture[i]);
      if (t >= resume * samples && t < (resume + 10) * samples)
        restart.Add(echo[t], 0, capture[i]);
      if (t >= start * samples && t < end * samples)
        duet.Add(echo[t], spoken[t], capture[i]);
      if (t >= jump * samples) step.Add(echo[t], 0, capture[i]);
    }
    if (!recovery && frame >= jump + 4) {
      run = step.Reduction() >= 6 ? run + 1 : 0;
      if (run == 5) recovery = (frame - jump) * 10;
    }
  }
  std::printf(
      "Capture %dms RT60 / pause %ds / gain %d%%: echo %.1f dB, first 100 ms "
      "%.1f dB, local %.1f%%, double talk %.1f dB, jump %d ms, false voice "
      "%d\n",
      tail, pause, gain, solo.Reduction(), restart.Reduction(),
      100 * duet.Retention(), duet.ReturnLoss(), recovery, lit);
  Require(solo.Reduction() >= (gain == 100 ? 18 : 15), "far end leakage");
  Require(lit == 0, "false speech indicator");
  Require(restart.Reduction() >= 15, "first word after pause");
  Require(duet.Retention() >= .85 && duet.ReturnLoss() >= 10, "double talk");
  Require(recovery > 0 && recovery <= 400, "120ms jump");
}
}  // namespace
int main() {
  VerifySettings();
  VerifyDenoising();
  VerifyLiveSwitch();
  Room(150, 5, 100);
  Room(250, 30, 100);
  Room(150, 5, 200);
  return 0;
}
