#ifndef RUNNER_MICROPHONE_GAIN_H_
#define RUNNER_MICROPHONE_GAIN_H_

#include <cstdint>

int64_t MicrophoneCapturePulse();

// Call on the Flutter platform thread, after WebRTC has started capturing.
// Changes only this process's outgoing audio, never the Windows input level.
bool SetMicrophoneGain(int percent);
bool AttachMicrophoneProcessing();
bool EnableMicrophoneActivity(bool enabled);
int TakeMicrophoneActivity();
void ShutdownMicrophoneGain();

#endif  // RUNNER_MICROPHONE_GAIN_H_
