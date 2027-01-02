#ifndef RUNNER_WINDOWS_SHELL_H_
#define RUNNER_WINDOWS_SHELL_H_

#include <windows.h>
#include <shellapi.h>

#include <optional>
#include <string>
#include <vector>

namespace tuomeng::shell {
constexpr ULONG_PTR kInvite = 0x544d4a31u;
constexpr size_t kMaxInvite = 4096;

inline bool ValidLink(const std::string& link) {
  return link.size() <= kMaxInvite && link.rfind("tuomeng://join?", 0) == 0 &&
         link.find_first_of("\r\n\"") == std::string::npos &&
         link.find('\0') == std::string::npos;
}

inline void Forward(HWND receiver, DWORD pid, const std::string& link) {
  if (!ValidLink(link)) return;
  const HANDLE process = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return;
  std::vector<wchar_t> other(32768), self(32768);
  DWORD size = static_cast<DWORD>(other.size());
  const bool same = ::QueryFullProcessImageNameW(process, 0, other.data(), &size) &&
      ::GetModuleFileNameW(nullptr, self.data(), static_cast<DWORD>(self.size())) &&
      ::CompareStringOrdinal(self.data(), -1, other.data(), -1, TRUE) == CSTR_EQUAL;
  ::CloseHandle(process);
  if (!same) return;
  COPYDATASTRUCT data{kInvite, static_cast<DWORD>(link.size()), const_cast<char*>(link.data())};
  DWORD_PTR result = 0;
  ::SendMessageTimeoutW(receiver, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&data),
                        SMTO_ABORTIFHUNG | SMTO_BLOCK, 900, &result);
}

inline bool Startup(bool* requested = nullptr) {
  constexpr auto key = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  constexpr auto name = L"TuoMeng";
  std::vector<wchar_t> file(32768);
  if (!::GetModuleFileNameW(nullptr, file.data(), static_cast<DWORD>(file.size()))) return false;
  const std::wstring command = std::wstring(L"\"") + file.data() + L"\"";
  if (!requested) {
    std::vector<wchar_t> value(32772);
    DWORD size = static_cast<DWORD>(value.size() * sizeof(wchar_t));
    return ::RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_SZ, nullptr,
        value.data(), &size) == ERROR_SUCCESS && command == value.data();
  }
  if (!*requested) {
    const auto status = ::RegDeleteKeyValueW(HKEY_CURRENT_USER, key, name);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  const DWORD bytes = static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t));
  return ::RegSetKeyValueW(HKEY_CURRENT_USER, key, name, REG_SZ,
      command.c_str(), bytes) == ERROR_SUCCESS;
}

inline std::optional<int64_t> AvailableBytes(const std::string& path) {
  const int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                           path.c_str(), -1, nullptr, 0);
  if (length < 1) return std::nullopt;
  std::vector<wchar_t> directory(static_cast<size_t>(length));
  if (!::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.c_str(), -1,
                             directory.data(), length)) return std::nullopt;
  ULARGE_INTEGER free_bytes{};
  if (!::GetDiskFreeSpaceExW(directory.data(), &free_bytes, nullptr, nullptr)) return std::nullopt;
  return static_cast<int64_t>(free_bytes.QuadPart);
}

inline bool TraceNotice(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND;
  wcscpy_s(data.szInfoTitle, L"\u6258\u68a6 \u00b7 \u56de\u58f0\u8bca\u65ad\u5f55\u97f3");
  wcscpy_s(data.szInfo,
      L"\u6b63\u5728\u4e0a\u4f20\u9ea6\u514b\u98ce\u548c\u7535\u8111\u64ad\u653e\u58f0"
      L"\uff0c\u5305\u62ec\u961f\u53cb\u8bed\u97f3\u3002\u4e91\u7aef\u4fdd\u7559 20 \u5206\u949f"
      L"\uff0c\u95ed\u9ea6\u5373\u505c\u3002\u8bf7\u786e\u4fdd\u961f\u53cb\u77e5\u60c5\u3002");
  return ::Shell_NotifyIconW(NIM_MODIFY, &data) != FALSE;
}

inline bool TrayHint(HWND window, bool mention = false) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;  // tray_manager uses the runner HWND and notification id 1.
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO | (mention ? 0 : NIIF_NOSOUND);
  wcscpy_s(data.szInfoTitle, L"\u6258\u68a6");
  if (mention) {
    wcscpy_s(data.szInfo, L"\u6587\u5b57\u9891\u9053\u6709\u4eba\u63d0\u5230\u4e86\u4f60\u3002");
  } else {
    wcscpy_s(data.szInfo, L"\u6258\u68a6\u4ecd\u5728\u540e\u53f0\u8fd0\u884c\uff0c"
      L"\u70b9\u51fb\u6258\u76d8\u56fe\u6807\u53ef\u91cd\u65b0\u6253\u5f00\u3002");
  }
  return ::Shell_NotifyIconW(NIM_MODIFY, &data) != FALSE;
}
}  // namespace tuomeng::shell
#endif
