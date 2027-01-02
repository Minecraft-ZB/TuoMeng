#pragma once

#include <windows.h>
#include <charconv>
#include <cstdint>
#include <string>

namespace tuomeng {

inline bool SourceNumber(const std::string& id, uintptr_t* number) {
  const auto end = id.data() + id.size();
  auto value = std::from_chars(id.data(), end, *number);
  return value.ec == std::errc{} && value.ptr == end;
}

inline DWORD ScreenWindowPid(const std::string& id, RECT* bounds) {
  uintptr_t value = 0;
  if (!SourceNumber(id, &value) || !value) return 0;
  auto window = reinterpret_cast<HWND>(value);
  DWORD pid = 0;
  if (!IsWindow(window) || !GetWindowThreadProcessId(window, &pid)) return 0;
  if (bounds && !GetWindowRect(window, bounds)) return 0;
  return pid;
}

struct ScreenBounds {
  uintptr_t index = 0;
  uintptr_t next = 0;
  RECT bounds{};
};

inline BOOL CALLBACK FindDisplay(HMONITOR, HDC, LPRECT rect, LPARAM data) {
  auto* selection = reinterpret_cast<ScreenBounds*>(data);
  if (selection->next++ != selection->index) return TRUE;
  selection->bounds = *rect;
  return FALSE;
}

inline RECT ScreenSizeHint(const std::string& id) {
  ScreenBounds selection;
  if (SourceNumber(id, &selection.index)) {
    EnumDisplayMonitors(nullptr, nullptr, FindDisplay,
                        reinterpret_cast<LPARAM>(&selection));
  }
  return selection.bounds;
}

}  // namespace tuomeng
