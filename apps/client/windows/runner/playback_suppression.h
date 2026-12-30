#ifndef RUNNER_PLAYBACK_SUPPRESSION_H_
#define RUNNER_PLAYBACK_SUPPRESSION_H_

#include <string>

struct IMMDevice;

namespace tuomeng {

enum class EchoMode;
EchoMode SelectMode(const std::string& pref, IMMDevice* device,
                    const std::wstring& id);

struct PlaybackInfo {
  const char* state;
  const char* mode;
  int delay_ms = -1;
  int reduction_db = -1;
};

bool ConfigurePlaybackSuppression(bool enabled, const std::string& endpoint,
                                  const std::string& mode);
PlaybackInfo ReadPlaybackInfo();
const char* PlaybackSuppressionStatus();
void StopPlaybackSuppression();
void ResetPlaybackAnalysis();
// True only for confirmed far-end-only echo. Do not boost that residue.
bool SuppressPlayback(int frames, int capacity, float* samples);

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_SUPPRESSION_H_
