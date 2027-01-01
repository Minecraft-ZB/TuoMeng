#include "../../apps/client/windows/runner/startup_bounds.h"

// Regression: a 100% monitor to the left of a 150% primary monitor.
constexpr auto left = CenteredWindowBounds(-2560, 0, 0, 1392, 1120, 740, 96);
static_assert(left.x == -1840 && left.y == 326);
static_assert(left.width == 1120 && left.height == 740);

constexpr auto primary = CenteredWindowBounds(0, 0, 3840, 2100, 1120, 740, 144);
static_assert(primary.x == 1080 && primary.y == 495);
static_assert(primary.width == 1680 && primary.height == 1110);

constexpr auto above = CenteredWindowBounds(40, -1080, 1920, 0, 1120, 740, 120);
static_assert(above.x == 280 && above.y == -1003);

constexpr auto small = CenteredWindowBounds(0, 32, 1024, 720, 1120, 740, 144);
static_assert(small.x == 0 && small.y == 32);
static_assert(small.width == 1024 && small.height == 688);

constexpr auto fallback = CenteredWindowBounds(0, 0, 1200, 800, 1120, 740, 0);
static_assert(fallback.x == 40 && fallback.y == 30);

constexpr SavedPlacement previous{{-2240, 70, 1120, 740}, 96, 1};
static_assert(ValidPlacement(previous));
static_assert(OnWorkArea(previous.normal, -2560, 0, 0, 1400));
static_assert(!OnWorkArea(previous.normal, 0, 0, 1920, 1040));
static_assert(!ValidPlacement({{-32000, -32000, 800, 520}, 96, 0}));
static_assert(!ValidPlacement({{0, 0, 800, 520}, 0, 1}));
constexpr auto mixed = FitPlacement(previous, -2560, 0, 0, 1400, 144);
static_assert(mixed.x == -2240 && mixed.y == 70 && mixed.width == 1680);
constexpr auto scaled = FitPlacement({{100, 120, 770, 570}, 96, 0},
                                     0, 0, 1920, 990, 192);
static_assert(scaled.height == 990 && scaled.y == 0);
static_assert(scaled.width == 1540 && scaled.x == 100);
constexpr auto minimum = FitPlacement({{200, 150, 300, 220}, 96, 0},
                                      0, 0, 1920, 990, 192);
static_assert(minimum.width == 1360 && minimum.height == 920);
static_assert(minimum.y == 70);

int main() { return 0; }
