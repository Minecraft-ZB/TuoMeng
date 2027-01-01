#include "../../apps/client/windows/runner/microphone_gain_filter.h"
#include "../../apps/client/windows/runner/microphone_activity.h"

#include <cassert>
#include <cmath>
#include <limits>

int main() {
  tuomeng::MicrophoneActivity meter;
  const float speech[] = {1280, -1280, 1280, -1280};
  const float quiet[] = {0, 0, 0, 0};
  meter.Measure(4, 4, speech);
  assert(meter.Take() == -1);
  meter.Enable(true);
  meter.Measure(4, 4, nullptr);
  meter.Measure(5, 4, speech);
  assert(meter.Take() == -1);
  assert(!meter.Measure(4, 4, quiet));
  assert(meter.Take() == 0);
  assert(meter.Measure(4, 4, speech));
  meter.Measure(4, 4, quiet);
  assert(meter.Take() == 1280);
  assert(meter.Take() == -1);
  meter.Measure(4, 4, speech);
  meter.Enable(false);
  meter.Enable(true);
  assert(meter.Take() == -1);

  tuomeng::MicrophoneGainFilter filter;
  float voice[] = {1000.0f, -2000.0f, 0.0f, 1000.0f, 42.0f};
  assert(!filter.Set(-1));
  assert(!filter.Set(201));
  filter.Initialize(1);
  filter.Process(4, 4, voice);
  assert(voice[0] == 1000.0f && voice[1] == -2000.0f);
  assert(filter.Set(200));
  filter.Process(4, 4, voice);
  assert(voice[0] == 1250.0f && voice[1] == -3000.0f);
  assert(voice[2] == 0.0f && voice[3] == 2000.0f);
  assert(voice[4] == 42.0f);
  // Invalid volume changes leave the current setting intact.
  assert(!filter.Set(400));
  filter.Process(4, 4, voice);
  assert(voice[0] == 2500.0f && voice[1] == -6000.0f);

  float peak[] = {24000.0f, -12000.0f, -24000.0f};
  filter.Process(3, 3, peak);
  assert(peak[0] <= 32601.0f && peak[0] > 32599.0f);
  assert(std::fabs(2.0f * peak[1] + peak[0]) < 0.01f);
  assert(std::fabs(peak[2] + peak[0]) < 0.01f);

  float following[] = {1000, 1000};
  filter.Process(2, 2, following);
  assert(following[1] < 1460 && following[1] > 1350);
  // Stereo endpoints supply a shared-mode downmix to the DSP.
  filter.Initialize(2);
  assert(filter.Set(150));
  float stereo_downmix[] = {1000, 2000};
  filter.Process(2, 2, stereo_downmix);
  assert(stereo_downmix[0] == 1500 && stereo_downmix[1] == 3000);
  assert(filter.Set(200));
  filter.Initialize(1);
  assert(filter.Set(50));
  filter.Process(5, 4, voice);
  filter.Process(0, 4, voice);
  filter.Process(4, 4, nullptr);
  assert(voice[0] == 2500.0f && voice[4] == 42.0f);
  filter.Process(4, 4, voice);
  assert(voice[0] == 1250.0f);

  float invalid[] = {std::numeric_limits<float>::quiet_NaN(), 12.0f};
  filter.Process(2, 2, invalid);
  assert(invalid[0] == 0.0f && invalid[1] == 6.0f);
  assert(filter.Set(0));
  filter.Process(4, 4, voice);
  for (int i = 0; i < 4; ++i) assert(voice[i] == 0.0f);
  assert(voice[4] == 42.0f);
  assert(filter.Set(100));
  filter.Process(1, 1, &voice[4]);
  assert(voice[4] == 42.0f);

  // Simulate a rate change during capture and a complete 48 kHz block.
  assert(filter.Set(200));
  filter.Reset();
  float frame[480] = {};
  frame[0] = 500.0f;
  frame[479] = -500.0f;
  filter.Process(480, 480, frame);
  assert(frame[0] == 1000.0f && frame[479] == -1000.0f);
  filter.Process(480, 480, frame, true);
  assert(frame[0] == 1000.0f && frame[479] == -1000.0f);
  filter.Process(480, 480, frame, false);
  assert(frame[479] == -2000.0f);
  assert(filter.Set(0));
  filter.Process(480, 480, frame, true);
  assert(frame[0] == 0.0f && frame[479] == 0.0f);
  return 0;
}
