#include "acoustic_processor.h"

#include <algorithm>
#include <cmath>
#include <optional>
#include "api/audio/audio_processing.h"
#include "modules/audio_processing/aec3/echo_canceller3.h"

namespace tuomeng {
namespace {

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
    config.filter.refined.length_blocks = 36;
    config.filter.coarse.length_blocks = 24;
    config.filter.initial_state_seconds = 2.5f;
    config.filter.high_pass_filter_echo_reference = true;
    config.delay.delay_selection_thresholds = {3, 8};
    config.echo_removal_control.has_clock_drift = true;
    config.render_levels.render_power_gain_db = 8;
    config.echo_model.render_pre_window_size = 2;
    config.echo_model.render_post_window_size = 2;
    webrtc::EchoCanceller3Config::Validate(&config);
    return std::make_unique<webrtc::EchoCanceller3>(
        config, std::nullopt, rate, render, capture);
  }
};

}  // namespace

struct AcousticProcessor::Impl {
  rtc::scoped_refptr<webrtc::AudioProcessing> apm;
  webrtc::StreamConfig mono{48000, 1};
  int delay = -1;
  int applied = -1;
};

AcousticProcessor::AcousticProcessor(int flags) : impl_(std::make_unique<Impl>()) {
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
}

AcousticProcessor::~AcousticProcessor() = default;
int AcousticProcessor::Applied() const { return impl_->applied; }
int AcousticProcessor::Delay() const { return impl_->delay; }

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
        apm.set_stream_delay_ms(0)) return false;
  }
  Block input{}, output{};
  for (size_t i = 0; i < input.size(); ++i)
    input[i] = std::clamp(capture[i] / 32768.f, -1.f, 1.f);
  const float* in[] = {input.data()};
  float* out[] = {output.data()};
  if (apm.ProcessStream(in, mono, mono, out)) return false;
  for (size_t i = 0; i < output.size(); ++i)
    capture[i] = std::isfinite(output[i]) ? output[i] * 32768.f : 0;
  impl_->delay = apm.GetStatistics().delay_ms.value_or(-1);
  return true;
}

}  // namespace tuomeng
