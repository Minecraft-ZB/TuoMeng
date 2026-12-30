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

int main() { return 0; }
