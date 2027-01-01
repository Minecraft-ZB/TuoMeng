#pragma once

#include <cwctype>
#include <string>
#include "echo_mode.h"

namespace tuomeng {

// Audio/Video minor classes from the Bluetooth assigned numbers. An unknown
// A2DP device keeps the endpoint form factor. Transport alone is ambiguous.
inline EchoMode OutputMode(bool bluetooth, unsigned cod, bool headphones,
                           std::wstring model = {}) {
  // Some Bluetooth loudspeakers identify as wearable headsets in both
  // Windows and CoD. Only use the real parent model, never "Headphones (...)"
  // or a localized generic endpoint label. Do not retain or log the name.
  if (bluetooth && !model.empty()) {
    for (auto& ch : model) ch = static_cast<wchar_t>(std::towlower(ch));
    const auto has = [&model](const wchar_t* text) {
      return model.find(text) != std::wstring::npos;
    };
    if (has(L"headphone") || has(L"earbud") || has(L"headset") ||
        has(L"\u8033\u673a")) return EchoMode::headphones;
    if (has(L"speaker") || has(L"soundbar") || has(L"\u97f3\u7bb1") ||
        has(L"\u97f3\u54cd")) return EchoMode::bluetooth;
  }
  if (bluetooth && ((cod >> 8) & 31) == 4) {
    switch ((cod >> 2) & 63) {
      case 1: case 2: case 6: return EchoMode::headphones;
      case 5: case 7: case 8: case 10: return EchoMode::bluetooth;
    }
  }
  if (headphones) return EchoMode::headphones;
  return bluetooth ? EchoMode::bluetooth : EchoMode::speaker;
}

}  // namespace tuomeng
