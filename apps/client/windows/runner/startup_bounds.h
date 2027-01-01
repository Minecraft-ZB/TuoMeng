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

// Keep a normal rectangle separate from the maximized state. Windows uses
// sentinel coordinates for minimized windows, never store or restore those.
struct SavedPlacement {
  StartupBounds normal;
  int dpi;
  int maximized;
};

constexpr bool ValidPlacement(const SavedPlacement& saved) {
  return saved.dpi >= 48 && saved.dpi <= 960 &&
      saved.normal.width >= 160 && saved.normal.height >= 120 &&
      saved.normal.width <= 65536 && saved.normal.height <= 65536 &&
      saved.normal.x > -32000 && saved.normal.x < 65536 &&
      saved.normal.y > -32000 && saved.normal.y < 65536 &&
      (saved.maximized == 0 || saved.maximized == 1);
}

constexpr bool OnWorkArea(const StartupBounds& rect, int left, int top,
                          int right, int bottom) {
  const int x = rect.x > left ? rect.x : left;
  const int y = rect.y > top ? rect.y : top;
  const int end_x = rect.x + rect.width < right ? rect.x + rect.width : right;
  const int end_y = rect.y + rect.height < bottom ? rect.y + rect.height : bottom;
  return end_x > x && end_y > y &&
      2LL * (end_x - x) * (end_y - y) >=
          static_cast<long long>(rect.width) * rect.height;
}

constexpr StartupBounds FitPlacement(const SavedPlacement& saved, int left,
                                     int top, int right, int bottom, int dpi) {
  const auto logical = [saved](int pixels, int minimum) {
    const int value = (pixels * 96 + saved.dpi / 2) / saved.dpi;
    return value < minimum ? minimum : value;
  };
  auto rect = CenteredWindowBounds(left, top, right, bottom,
      logical(saved.normal.width, 680), logical(saved.normal.height, 460), dpi);
  const auto fit = [](int value, int lower, int upper) {
    return value < lower ? lower : value > upper ? upper : value;
  };
  rect.x = fit(saved.normal.x, left, right - rect.width);
  rect.y = fit(saved.normal.y, top, bottom - rect.height);
  return rect;
}

#endif  // RUNNER_STARTUP_BOUNDS_H_
