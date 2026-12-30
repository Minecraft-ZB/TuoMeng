#ifndef RUNNER_DEFAULT_AUDIO_DEVICES_H_
#define RUNNER_DEFAULT_AUDIO_DEVICES_H_

#include <optional>
#include <string>

struct DefaultAudioDevices {
  std::string input_id;
  std::string output_id;
};

// Call on the COM-initialized runner thread. An empty ID means that no
// endpoint exists for that direction. On failure, keep the previous snapshot.
std::optional<DefaultAudioDevices> ReadDefaultAudioDevices();

#endif  // RUNNER_DEFAULT_AUDIO_DEVICES_H_
