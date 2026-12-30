#ifndef RUNNER_PLAYBACK_SUPPRESSION_H_
#define RUNNER_PLAYBACK_SUPPRESSION_H_

#include <string>

namespace tuomeng {

bool ConfigurePlaybackSuppression(bool enabled, const std::string& endpoint);
const char* PlaybackSuppressionStatus();
void StopPlaybackSuppression();
void ResetPlaybackAnalysis();
void SuppressPlayback(int frames, int capacity, float* samples);

}  // namespace tuomeng

#endif  // RUNNER_PLAYBACK_SUPPRESSION_H_
