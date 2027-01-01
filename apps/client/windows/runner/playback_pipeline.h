#pragma once

#ifdef TUOMENG_USE_APM
#include "acoustic_pipeline.h"
#else
#include "legacy_playback_pipeline.h"
namespace tuomeng {
using PlaybackPipeline = LegacyPlaybackPipeline;
}
#endif
