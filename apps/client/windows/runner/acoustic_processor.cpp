#include <algorithm>
#include <atomic>
#include <cmath>
#include <optional>

#include "acoustic_processor.h"
#include "api/audio/audio_processing.h"
#include "legacy_playback_pipeline.h"
#include "modules/audio_processing/aec3/echo_canceller3.h"
#include "rnnoise.h"
#include "speech_recovery.h"

namespace tuomeng {
namespace {

std::atomic<bool> enhanced_noise{false};
std::atomic<bool> compatibility_echo{false};

using NoiseState = std::unique_ptr<DenoiseState, decltype(&rnnoise_destroy)>;
NoiseState CreateNoiseState() {
  // RNNoise v0.1.1 lazily initializes shared FFT tables on its first frame.
  // C++ static initialization serializes that call across replacement tracks.
  static const bool ready = [] {
    if (rnnoise_get_frame_size() != 480) return false;
    NoiseState warm(rnnoise_create(nullptr), rnnoise_destroy);
    if (!warm) return false;
    AcousticProcessor::Block silence{}, result{};
    rnnoise_process_frame(warm.get(), result.data(), silence.data());
    return true;
  }();
  return NoiseState(ready ? rnnoise_create(nullptr) : nullptr, rnnoise_destroy);
}

class EchoFactory final : public webrtc::EchoControlFactory {
 public:
  std::unique_ptr<webrtc::EchoControl> Create(int rate, int render,
                                              int capture) override {
    webrtc::EchoCanceller3Config config;
    // At 16 kHz the low band has 64 samples per 4-ms block. The delay
    // estimator advances by 24 blocks per matched filter. Seven filters
    // cover 600 ms including the headroom for delayed Bluetooth playback.
    config.delay.num_filters = 7;
    config.delay.delay_headroom_samples = 32;
    config.filter.refined.length_blocks = 15;
    config.filter.refined_initial.length_blocks = 12;
    config.filter.coarse_initial.length_blocks = 12;
    config.filter.coarse.length_blocks = 13;
    config.filter.initial_state_seconds = 2.5f;
    config.filter.high_pass_filter_echo_reference = true;
    config.delay.delay_selection_thresholds = {3, 8};
    config.echo_removal_control.has_clock_drift = true;
    config.render_levels.render_power_gain_db = 12;
    config.echo_model.render_pre_window_size = 2;
    config.echo_model.render_post_window_size = 2;
    webrtc::EchoCanceller3Config::Validate(&config);
    return std::make_unique<webrtc::EchoCanceller3>(config, std::nullopt, rate,
                                                    render, capture);
  }
};

}  // namespace

struct AcousticProcessor::Impl {
  NoiseState noise = CreateNoiseState();
  bool drain_noise = false;
  float noise_gain = 1.f;
  std::unique_ptr<LegacyPlaybackPipeline> compatibility;
  uint64_t clock_ms = 0;
  int pending_audio = 0;
  double processed_power = 0;
  rtc::scoped_refptr<webrtc::AudioProcessing> apm;
  webrtc::StreamConfig mono{48000, 1};
  std::unique_ptr<SpeechRecovery> restore;
  int delay = -1;
  int applied = -1;
};

AcousticProcessor::AcousticProcessor(int flags)
    : impl_(std::make_unique<Impl>()) {
  webrtc::AudioProcessing::Config config;
  config.high_pass_filter.enabled = true;
  config.echo_canceller.enabled = (flags & kEcho) != 0;
  config.noise_suppression.enabled = (flags & kNoise) != 0;
  config.noise_suppression.level = decltype(config.noise_suppression)::kLow;
  config.gain_controller1.enabled = false;
  config.gain_controller2.enabled = (flags & kAutomatic) != 0;
  auto& digital = config.gain_controller2.adaptive_digital;
  digital.enabled = config.gain_controller2.enabled;
  digital.initial_gain_db = 0;
  digital.max_gain_db = 4;
  digital.max_output_noise_level_dbfs = -55;
  webrtc::AudioProcessingBuilder builder;
  if (config.echo_canceller.enabled)
    builder.SetEchoControlFactory(std::make_unique<EchoFactory>());
  impl_->apm = builder.SetConfig(config).Create();
  if (!impl_->apm || impl_->apm->Initialize() != 0) return;
  const auto active = impl_->apm->GetConfig();
  impl_->applied = (active.echo_canceller.enabled ? kEcho : 0) |
                   (active.noise_suppression.enabled ? kNoise : 0) |
                   (active.gain_controller2.enabled ? kAutomatic : 0);
  if (impl_->applied == kAll)
    impl_->restore = std::make_unique<SpeechRecovery>();
  if (impl_->applied & kEcho) {
    impl_->compatibility =
        std::make_unique<LegacyPlaybackPipeline>(EchoMode::bluetooth);
  }
}

AcousticProcessor::~AcousticProcessor() = default;
int AcousticProcessor::Applied() const { return impl_->applied; }
int AcousticProcessor::Delay() const { return impl_->delay; }
unsigned AcousticProcessor::Adjustments() const {
  return impl_->restore ? impl_->restore->Adjustments() : 0;
}
double AcousticProcessor::ProcessedPower() const { return impl_->processed_power; }
bool AcousticProcessor::EnhancedNoise() { return enhanced_noise.load(); }
bool AcousticProcessor::LegacyEcho() { return compatibility_echo.load(); }

bool AcousticProcessor::Restart() {
  // Only replace the DSP. The WASAPI stream, track, mute state, and user
  // settings remain owned by their existing capture session.
  const int flags = impl_->applied;
  if (flags < 0) return false;
  AcousticProcessor replacement(flags);
  if (replacement.Applied() != flags) return false;
  impl_.swap(replacement.impl_);
  return true;
}

bool AcousticProcessor::SetEnhancedNoiseSuppression(bool enabled) {
  if (enabled && rnnoise_get_frame_size() != 480) return false;
  enhanced_noise.store(enabled);
  return true;
}

bool AcousticProcessor::SetLegacyEcho(bool enabled) {
  compatibility_echo.store(enabled);
  return true;
}

bool AcousticProcessor::Process(const Block& render, float* capture) {
  if (impl_->applied < 0) return false;
  auto& apm = *impl_->apm;
  const auto& mono = impl_->mono;
  // Analyze the render signal even on silence. A pause must not throw
  // away the learned acoustic path or shorten the Bluetooth delay.
  if (impl_->applied & kEcho) {
    const float* far_channels[] = {render.data()};
    Block reverse{};
    float* analyzed[] = {reverse.data()};
    if (apm.ProcessReverseStream(far_channels, mono, mono, analyzed) ||
        apm.set_stream_delay_ms(0))
      return false;
  }
  Block input{}, output{};
  for (size_t i = 0; i < input.size(); ++i)
    input[i] = std::clamp(capture[i] / 32768.f, -1.f, 1.f);
  if (std::any_of(input.begin(), input.end(), [](float v) { return v != 0; }))
    impl_->pending_audio = 4;
  else if (impl_->pending_audio)
    --impl_->pending_audio;
  const float* in[] = {input.data()};
  float* out[] = {output.data()};
  if (apm.ProcessStream(in, mono, mono, out)) return false;
  impl_->processed_power = 0;
  for (float v : output) impl_->processed_power += v * v;
  if (!std::isfinite(impl_->processed_power)) return false;
  impl_->delay = apm.GetStatistics().delay_ms.value_or(-1);
  // Keep the primary path warm during a live switch. Compatibility runs
  // the previous residual algorithm only on already-processed samples.
  // It cannot publish a raw capture frame, open a device or alter mute.
  const bool legacy = impl_->compatibility && compatibility_echo.load();
  Block alternate{};
  if (legacy) {
    for (size_t i = 0; i < output.size(); ++i)
      alternate[i] = output[i] * 32768.f;
    impl_->compatibility->ProcessReference(480, alternate.data(), render,
                                            impl_->clock_ms += 10);
  }
  if (impl_->restore) {
    impl_->restore->Apply(input, output, render, impl_->delay);
    if (impl_->delay <= 0 && impl_->restore->EnvelopeDelay() > 0)
      impl_->delay = impl_->restore->EnvelopeDelay();
  }
  for (size_t i = 0; i < output.size(); ++i) {
    const float processed = legacy ? alternate[i] : output[i] * 32768.f;
    if (!std::isfinite(processed)) return false;
    capture[i] = processed;
  }
  if (impl_->noise) {
    if (enhanced_noise.load()) {
      // RNNoise expects PCM16 magnitudes. Its one-frame lookahead is paid
      // only when explicitly enabled, before microphone gain and limiting.
      const float probability =
          rnnoise_process_frame(impl_->noise.get(), output.data(), capture);
      // The stock model passes some stationary broadband hiss even with a
      // very low speech probability. Ease that floor down over several frames
      // and reopen immediately on likely speech. Never gate whole syllables.
      const float target = std::clamp(.32f + probability, .32f, 1.f);
      const float gain = std::max(target, impl_->noise_gain * .92f);
      for (size_t i = 0; i < output.size(); ++i) {
        const float ramp = static_cast<float>(i + 1) / output.size();
        capture[i] = output[i] * (impl_->noise_gain +
                                 (gain - impl_->noise_gain) * ramp);
        if (!std::isfinite(capture[i])) return false;
      }
      impl_->noise_gain = gain;
      impl_->drain_noise = true;
    } else if (impl_->drain_noise) {
      input.fill(0);
      rnnoise_process_frame(impl_->noise.get(), output.data(), input.data());
      impl_->noise_gain = 1.f;
      impl_->drain_noise = false;
    }
  }
  // Digital silence must stay exact, even if the echo canceller synthesizes
  // comfort noise. Leave the full lookahead tail alone after actual speech.
  if (!impl_->pending_audio) std::fill_n(capture, 480, 0.f);
  return true;
}

}  // namespace tuomeng
