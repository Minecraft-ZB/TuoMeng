#pragma once

#include <cstdint>
#include <vector>

namespace tuomeng {
void SelectCueOutput(const char* endpoint);
bool PlayCue(const std::vector<uint8_t>& wav);
void StopCues();
}  // namespace tuomeng
