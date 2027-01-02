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

// A third independent playback source enters and leaves every 500 ms.
// Its presence alone must never restart capture. A real step in speaker
// gain and a small *decrease* in delay both used to poison the old model
// long after the extra source left. Keep testing the original processor.
enum class Change { voices, volume, delay };
void RepeatedChanges(Change change) {
  constexpr int total = 1600;
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  std::vector<float> rendered(total * samples), echo(total * samples),
      local(total * samples);
  Noise first{81178}, third{72839}, second{55374}, noise{4321};
  float a = 0, b = 0, c = 0;
  Metrics after, duet;
  int adjustments = 0;
  for (int frame = 0; frame < total; ++frame) {
    const bool visiting = frame >= 400 && frame < 950 && frame % 100 < 50;
    const bool changed = frame >= 400 && !visiting;
    const int lag = change == Change::delay && changed ? 26 : 28;
    const float volume = change != Change::volume ? .43f :
        (visiting || frame >= 950 ? .72f : .37f);
    Block render{}, input{};
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i;
      a += .38f * (first.Next() - a);
      b += .31f * (third.Next() - b);
      c += .39f * (second.Next() - c);
      const float env = .77f + .23f * std::sin(.000529f * t);
      render[i] = rendered[t] = env * (.54f * a + (visiting ? .52f * b : 0.f));
      const int ref = t - lag * samples - 12;
      float x = ref < 0 ? 0 : rendered[ref];
      if (ref > 440)
        x += .16f * rendered[ref - 420] - .22f * rendered[ref - 320] +
             .32f * rendered[ref - 147];
      echo[t] = x * volume * 32768.f;
      local[t] = frame >= 1150 && frame < 1450 ? c * .09f * 32768.f : 0.f;
      input[i] = echo[t] + local[t] + noise.Next() * 21.f;
    }
    pipe->ProcessBlock(samples, input.data(), render, 2000 + frame * 10);
    Require(pipe->valid, "capture interrupted during room change");
    if (pipe->repair == CaptureRepair::realigned) ++adjustments;
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i - latency;
      if (t >= 1000 * samples && t < 1150 * samples)
        after.Add(echo[t], 0, input[i]);
      if (t >= 1150 * samples && t < 1450 * samples)
        duet.Add(echo[t], local[t], input[i]);
    }
  }
  std::printf("Source changes %d: adjustments %d, echo %.1f dB, local %.1f%%, "
              "double talk %.1f dB\n",
              static_cast<int>(change), adjustments, after.Reduction(),
              100 * duet.Retention(), duet.ReturnLoss());
  Require(after.Reduction() >= 18, "stale echo path after participant left");
  Require(duet.Retention() >= .85 && duet.ReturnLoss() >= 10,
          "subsequent local speech lost or echo restored");
  Require(change == Change::voices ? adjustments == 0 : adjustments > 0,
          "missing or spurious in-place acoustic repair");
}

// The quiet playback recovery is exposed to two clocks. A Bluetooth speaker
// can change its buffering by several frames while the AEC still reports
// the old delay. Use changing voiced harmonics, not a stationary sine wave.
void VerifyBluetoothTiming() {
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  constexpr int frames = 1150;
  constexpr std::array<int, 3> delays{30, 38, 41};
  constexpr int local_start = 820;
  std::vector<float> rendered(frames * samples), echoes(frames * samples),
      spoken(frames * samples);
  Metrics changing, duet;
  double playback_phase = 0, local_phase = 0;
  Noise hiss{695};
  for (int frame = 0; frame < frames; ++frame) {
    const int lag = frame < 300 ? delays[0] : delays[(frame / 90) % 3];
    Block playback{}, input{};
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i;
      playback_phase += (135 + (frame / 13 * 43) % 151) * 6.2831853 / 48000;
      local_phase += (209 + (frame / 17 * 53) % 147) * 6.2831853 / 48000;
      float voice = 0, interrupt = 0;
      for (int h = 1; h <= 12; h++) {
        voice += static_cast<float>(std::sin(h * playback_phase)) / (h + 1);
        interrupt += static_cast<float>(std::sin(h * local_phase)) / (h + 1);
      }
      playback[i] = rendered[t] =
          voice * (.080f + .024f * std::sin(.00072f * t));
      const int ref = t - lag * samples - 214 - t / 35000;
      echoes[t] = ref < 710 ? 0.f : 12600.f * (rendered[ref] +
          .42f * rendered[ref - 229] - .22f * rendered[ref - 709]);
      spoken[t] = frame < local_start ? 0.f : interrupt * 1150.f;
      input[i] = echoes[t] + spoken[t] + hiss.Next() * 15.f;
    }
    pipe->ProcessBlock(samples, input.data(), playback, 1000 + frame * 10);
    Require(pipe->valid, "Bluetooth capture stalled");
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i - latency;
      if (t < 300 * samples) continue;
      if (t < local_start * samples)
        changing.Add(echoes[t], 0, input[i]);
      else
        duet.Add(echoes[t], spoken[t], input[i]);
    }
  }
  std::printf("Bluetooth buffer steps: echo %.1f dB, local %.1f%%, "
              "double talk %.1f dB\n", changing.Reduction(),
              100 * duet.Retention(), duet.ReturnLoss());
  Require(changing.Reduction() >= 15, "Bluetooth echo during delay changes");
  Require(duet.Retention() >= .85 && duet.ReturnLoss() >= 10,
          "Bluetooth interruption suppressed or echo returned");
}

// The volume of the OS mix is not an upper bound on the echo captured by
// a nearby mic. Start a second voice during an 8 ms Bluetooth clock shift.
void CheckSpeakerGain() {
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  constexpr int frames = 1600, join = 1000;
  std::vector<float> rendered(frames * samples), echoes(frames * samples);
  Metrics arrival;
  double phase = 0, second = 0;
  for (int frame = 0; frame < frames; ++frame) {
    Block playback{}, input{};
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i;
      phase += (127 + (frame / 13 * 43) % 151) * 6.2831853 / 48000;
      second += (209 + (frame / 17 * 53) % 147) * 6.2831853 / 48000;
      float voice = 0;
      for (int h = 1; h <= 12; ++h) {
        voice += .014f * static_cast<float>(std::sin(h * phase)) / (h + 1);
        if (frame >= join)
          voice += .036f * static_cast<float>(std::sin(h * second)) / (h + 1);
      }
      playback[i] = rendered[t] = voice;
      const int ref = t - 620 * 48 - std::clamp((frame - join) * 2, 0, 384);
      const float wire = ref < 1730 ? 0.f : rendered[ref] +
          .21f * rendered[ref - 359] - .12f * rendered[ref - 920] +
          .18f * rendered[ref - 1730];
      input[i] = echoes[t] = 6.f * 32768.f * std::tanh(14.f * wire) / 14.f;
    }
    pipe->ProcessBlock(samples, input.data(), playback, 1000 + frame * 10);
    Require(pipe->valid, "Bluetooth capture stalled on join");
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i - latency;
      if (t >= (join + 62) * samples && t < (join + 462) * samples)
        arrival.Add(echoes[t], 0, input[i]);
    }
  }
  std::printf("Loud speaker on join: echo %.1f dB\n", arrival.Reduction());
  Require(arrival.Reduction() >= 36, "speaker restored as a second talker");
}

void VerifyAmbientNoise() {
  // First lock to an audible source. The same steady noise must not be
  // restored as speech when a much quieter participant starts talking.
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  Noise hiss{3882}, speaker{1771}, visitor{2034};
  std::vector<float> played(1100 * samples);
  float a = 0, b = 0;
  double ambient = 0, sent = 0;
  for (int frame = 0; frame < 1100; ++frame) {
    Block input{}, render{};
    const float level = frame < 400 ? .54f : frame < 700 ? 0 : .04f;
    for (int i = 0; i < samples; ++i) {
      const int t = frame * samples + i;
      a += .31f * (speaker.Next() - a);
      b += .16f * (visitor.Next() - b);
      played[t] = render[i] = level * (a + ((frame / 50) % 2 ? b : 0.f));
      const int ref = t - 28 * samples - 15;
      const float background = hiss.Next() * 1000.f;
      input[i] = (ref < 0 ? 0 : played[ref] * .4f * 32768.f) + background;
      if (frame >= 800) ambient += background * background;
    }
    pipe->ProcessBlock(samples, input.data(), render, 2000 + frame * 10);
    Require(pipe->valid, "ambient capture stalled");
    if (frame >= 800)
      for (float sample : input) sent += sample * sample;
  }
  std::printf("Stationary noise with quiet playback: %.1f dB\n",
              10 * std::log10(sent / ambient));
  Require(sent > 0 && sent < .5 * ambient, "speech recovery amplified hiss");
}

void VerifyRecoveryAndLevels() {
  auto pipe = std::make_unique<PlaybackPipeline>(EchoMode::bluetooth);
  Block silence{}, frame{};
  int64_t tick = 48000;
  auto check = [&](uint64_t stream, CaptureRepair expected) {
    pipe->ObserveClock(tick, stream);
    tick += 480;
    pipe->ProcessBlock(samples, frame.data(), silence,
                       static_cast<uint64_t>(tick / 48));
    Require(pipe->valid && pipe->repair == expected, "wrong recovery reason");
    Require(pipe->processor.Applied() == AcousticProcessor::kAll,
            "lost capture settings");
  };
  check(2, CaptureRepair::none);
  check(0, CaptureRepair::none);  // One unavailable render callback.
  check(2, CaptureRepair::none);
  pipe->Muted();
  check(2, CaptureRepair::none);  // A short push-to-talk transition.
  check(3, CaptureRepair::reference);
  tick += 12000;
  check(3, CaptureRepair::clock);
  frame.fill(14000);
  check(3, CaptureRepair::none);
  for (int i = 0; i < 160; i++) pipe->Muted();
  frame.fill(0);
  check(3, CaptureRepair::resumed);
  for (int i = 0; i < 8; i++) {
    check(3, CaptureRepair::none);
    for (float v : frame) Require(v == 0, "pre-mute samples resurfaced");
  }

  CaptureMeter meter;
  const CapturePower levels{120., 30., 7.5, 1.875, 7.5};
  meter.Observe(levels, 500, true, true, 280);
  auto& info = meter.report;
  info.MeasureAge(550);
  Require(info.input_dbfs == -6 && info.reference_dbfs == -12 &&
          info.apm_dbfs == -18 && info.filtered_dbfs == -24 &&
          info.output_dbfs == -18 && info.valid == 1 && info.references == 1 &&
          info.voiced == 1 && info.matches == 1 && info.delay_ms == 280 &&
          info.age_ms == 50, "inconsistent 10 ms level telemetry");
  meter.Muted(560);
  Require(info.muted && info.silent == 1 && info.valid == 1 &&
          info.input_dbfs == -120 && info.output_dbfs == -120 &&
          info.delay_ms == -1, "mute leaked previous levels");
  meter.Recovered(CaptureRepair::reopened);
  meter.Recovered(CaptureRepair::realigned);
  meter.Observe({}, 570, false, false, 270);
  Require(info.output_dbfs == -120 && info.valid == 2 && info.delay_ms == -1 &&
          info.recoveries == 2 && info.reopens == 1 &&
          info.recovery_reason == static_cast<int>(CaptureRepair::realigned),
          "stale capture levels or recovery count");
}
}  // namespace
int main() {
  VerifySettings();
  VerifyDenoising();
  VerifyLiveSwitch();
  VerifyRecoveryAndLevels();
  VerifyAmbientNoise();
  VerifyBluetoothTiming();
  CheckSpeakerGain();
  RepeatedChanges(Change::voices);
  RepeatedChanges(Change::volume);
  RepeatedChanges(Change::delay);
  Room(150, 5, 100);
  Room(250, 30, 100);
  Room(150, 5, 200);
  return 0;
}
