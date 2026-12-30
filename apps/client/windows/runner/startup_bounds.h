#ifndef RUNNER_STARTUP_BOUNDS_H_
#define RUNNER_STARTUP_BOUNDS_H_

struct StartupBounds {
  int x;
  int y;
  int width;
  int height;
};

// The work area is already in signed physical desktop coordinates. Only
// convert the desired logical size using the target monitor's DPI.
constexpr StartupBounds CenteredWindowBounds(int left, int top, int right,
                                           int bottom, int logical_width,
                                           int logical_height, int dpi) {
  const auto fit = [dpi](int logical, int available) {
    const auto pixels = (static_cast<long long>(logical) *
                         (dpi > 0 ? dpi : 96) + 48) / 96;
    return pixels < available ? static_cast<int>(pixels) : available;
  };
  const int width = fit(logical_width, right - left);
  const int height = fit(logical_height, bottom - top);
  return {left + (right - left - width) / 2, top + (bottom - top - height) / 2,
          width, height};
}

#endif  // RUNNER_STARTUP_BOUNDS_H_
