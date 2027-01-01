#ifndef TUOMENG_GAME_TOOLS_H_
#define TUOMENG_GAME_TOOLS_H_

#include <windows.h>
#include <flutter_windows.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <memory>
#include <string>

// A separate, optional, non-activating Win32 tool window. Never attach to a
// game's renderer or hook any keyboard input. Register only the four advertised
// combinations and release them on leaving the voice channel.
class GameTools final {
  using Value = flutter::EncodableValue;
  using Map = flutter::EncodableMap;
  using Channel = flutter::MethodChannel<Value>;
  static constexpr int first_command = 0x6250;
  static constexpr int shortcut_count = 4;
  static constexpr wchar_t window_class[] = L"TuoMeng.VoiceStatus.v1";
  HWND owner_ = nullptr;
  HWND overlay_ = nullptr;
  bool keys_ = false;
  bool through_ = true;
  std::wstring label_;
  std::unique_ptr<Channel> channel_;

  void DisableKeys() noexcept {
    if (!owner_) return;
    for (int i = 0; i < shortcut_count; ++i) {
      ::UnregisterHotKey(owner_, first_command + i);
    }
    keys_ = false;
  }

  bool SetKeys(bool enabled) noexcept {
    if (keys_ == enabled) return true;
    if (!enabled) {
      DisableKeys();
      return true;
    }
    constexpr UINT key[] = {'M', 'D', 'O', 'L'};
    for (int i = 0; i < shortcut_count; ++i) {
      if (!::RegisterHotKey(owner_, first_command + i,
                            MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT, key[i])) {
        DisableKeys();
        return false;
      }
    }
    keys_ = true;
    return true;
  }

  static LRESULT CALLBACK Proc(HWND window, UINT message, WPARAM wp,
                               LPARAM lp) noexcept {
    if (message == WM_NCCREATE) {
      ::SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(
          reinterpret_cast<CREATESTRUCTW*>(lp)->lpCreateParams));
    }
    auto* self = reinterpret_cast<GameTools*>(
        ::GetWindowLongPtrW(window, GWLP_USERDATA));
    if (self) {
      if (message == WM_NCHITTEST) return self->through_ ? HTTRANSPARENT : HTCAPTION;
      if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
      if (message == WM_ERASEBKGND) return 1;
      if (message == WM_PAINT) {
        PAINTSTRUCT ps{};
        HDC dc = ::BeginPaint(window, &ps);
        RECT bounds{};
        ::GetClientRect(window, &bounds);
        HBRUSH brush = ::CreateSolidBrush(RGB(21, 23, 31));
        ::FillRect(dc, &bounds, brush);
        ::DeleteObject(brush);
        const int line = (bounds.bottom - bounds.top) / 4;
        HFONT font = ::CreateFontW(-MulDiv(line, 15, 24), 0, 0, 0, FW_SEMIBOLD,
            FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH,
            L"Microsoft YaHei UI");
        auto old = ::SelectObject(dc, font);
        ::SetBkMode(dc, TRANSPARENT);
        const wchar_t* text = self->label_.c_str();
        for (int i = 0; *text && i < 4; ++i) {
          const wchar_t* stop = text;
          while (*stop && *stop != L'\n') ++stop;
          RECT row{line / 2, line * i, bounds.right - line / 3, line * (i+1)};
          ::SetTextColor(dc, i == 0 ? RGB(120, 230, 207) : RGB(241, 242, 246));
          ::DrawTextW(dc, text, static_cast<int>(stop-text), &row,
                      DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS);
          text = *stop ? stop + 1 : stop;
        }
        ::SelectObject(dc, old);
        ::DeleteObject(font);
        ::EndPaint(window, &ps);
        return 0;
      }
    }
    return ::DefWindowProcW(window, message, wp, lp);
  }

  void Hide() noexcept {
    if (overlay_) ::DestroyWindow(overlay_);
    overlay_ = nullptr;
    label_.clear();
  }

  bool Display(const std::string& utf8, bool through) {
    if (utf8.empty()) {
      Hide();
      return true;
    }
    const int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    if (length < 1 || length > 2048) return false;
    label_.resize(length);
    ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
        static_cast<int>(utf8.size()), label_.data(), length);
    through_ = through;
    const DWORD style = WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED |
        WS_EX_TOOLWINDOW | (through ? WS_EX_TRANSPARENT : 0);
    if (!overlay_) {
      auto instance = ::GetModuleHandleW(nullptr);
      WNDCLASSW wc{};
      wc.hInstance = instance;
      wc.lpszClassName = window_class;
      wc.lpfnWndProc = Proc;
      wc.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);
      if (!::RegisterClassW(&wc) && ::GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        return false;
      MONITORINFO info{};
      info.cbSize = sizeof(info);
      if (!::GetMonitorInfoW(::MonitorFromWindow(owner_, MONITOR_DEFAULTTONEAREST), &info))
        return false;
      const int dpi = static_cast<int>(FlutterDesktopGetDpiForMonitor(
          ::MonitorFromWindow(owner_, MONITOR_DEFAULTTONEAREST)));
      const auto& work = info.rcWork;
      overlay_ = ::CreateWindowExW(style, window_class, L"DreamLink", WS_POPUP,
          work.left + MulDiv(18, dpi, 96), work.top + MulDiv(42, dpi, 96),
          MulDiv(254, dpi, 96), MulDiv(104, dpi, 96),
          nullptr, nullptr, instance, this);
      if (!overlay_) return false;
      ::SetLayeredWindowAttributes(overlay_, 0, 225, LWA_ALPHA);
      ::ShowWindow(overlay_, SW_SHOWNOACTIVATE);
    }
    ::SetWindowLongPtrW(overlay_, GWL_EXSTYLE, style);
    ::InvalidateRect(overlay_, nullptr, FALSE);
    return true;
  }

 public:
  void Start(HWND owner, flutter::BinaryMessenger* messenger) {
    owner_ = owner;
    channel_ = std::make_unique<Channel>(messenger, "tuomeng/call_tools",
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const flutter::MethodCall<Value>& call,
        std::unique_ptr<flutter::MethodResult<Value>> result) {
      if (call.method_name() == "ducking") {
        DWORD preference = 1;
        DWORD bytes = sizeof(preference);
        const LSTATUS status = ::RegGetValueW(HKEY_CURRENT_USER,
            L"Software\\Microsoft\\Multimedia\\Audio", L"UserDuckingPreference",
            RRF_RT_REG_DWORD, nullptr, &preference, &bytes);
        // Windows attenuates other sound by default if no value was set.
        result->Success(Value(status == ERROR_FILE_NOT_FOUND ||
                              (status == ERROR_SUCCESS && preference < 3)));
        return;
      }
      if (call.method_name() != "update") return result->NotImplemented();
      const auto* args = std::get_if<Map>(call.arguments());
      if (!args) return result->Error("INVALID", "Invalid call tools settings");
      const auto flag = [args](const char* key) {
        auto found = args->find(Value(key));
        const bool* value = found == args->end() ? nullptr : std::get_if<bool>(&found->second);
        return value && *value;
      };
      auto title = args->find(Value("label"));
      auto label = title == args->end() ? nullptr :
          std::get_if<std::string>(&title->second);
      const bool registered = SetKeys(flag("keys"));
      const bool shown = Display(label ? *label : std::string{}, flag("through"));
      result->Success(Value(Map{{Value("keys"),Value(registered)},
                                {Value("overlay"),Value(shown)}}));
    });
  }

  bool Handle(WPARAM wp) {
    if (!channel_ || !keys_ || wp < static_cast<WPARAM>(first_command) ||
        wp >= static_cast<WPARAM>(first_command + shortcut_count))
      return false;
    channel_->InvokeMethod("action", std::make_unique<Value>(static_cast<int>(wp)-first_command));
    return true;
  }

  void Stop() {
    DisableKeys();
    Hide();
    if (channel_) channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
    owner_ = nullptr;
  }
};

#endif
