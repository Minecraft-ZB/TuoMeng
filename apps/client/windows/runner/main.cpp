#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <memory>

#include "flutter_window.h"
#include "utils.h"
#include "windows_shell.h"

namespace {

// Window property names are case insensitive. Escape uppercase letters so
// distinct, case-sensitive Dart profile IDs always select the right window.
std::wstring WindowTag(const std::wstring& profile) {
  std::wstring tag = L"TuoMeng.Profile.";
  for (const auto ch : profile) {
    if (ch >= L'A' && ch <= L'Z') tag += L'!';
    tag += ch;
  }
  return tag;
}

std::wstring MutexName(const std::wstring& tag) {
  wchar_t desktop[MAX_PATH] = {};
  DWORD size = 0;
  ::GetUserObjectInformationW(::GetThreadDesktop(::GetCurrentThreadId()),
                              UOI_NAME, desktop,
                              static_cast<DWORD>(sizeof(desktop)), &size);
  return L"Local\\" + tag + L":" + desktop;
}

struct WindowSearch {
  const wchar_t* tag;
  HWND found;
};

BOOL CALLBACK FindProfileWindow(HWND hwnd, LPARAM data) {
  auto* search = reinterpret_cast<WindowSearch*>(data);
  if (::GetPropW(hwnd, search->tag) != hwnd) return TRUE;
  search->found = hwnd;
  return FALSE;
}

// A rapid second launch may race the first window's creation. Activation
// is asynchronous. Only a validated invite uses a bounded COPYDATA send.
void ActivateExistingWindow(const std::wstring& tag, UINT activate,
                            const std::vector<std::string>& arguments) {
  WindowSearch search{tag.c_str(), nullptr};
  for (int attempt = 0; attempt < 40; ++attempt) {
    ::EnumWindows(FindProfileWindow, reinterpret_cast<LPARAM>(&search));
    if (search.found) {
      DWORD pid = 0;
      if (::GetWindowThreadProcessId(search.found, &pid)) {
        ::AllowSetForegroundWindow(pid);
        ::PostMessageW(search.found, activate, 0, 0);
        for (const auto& arg : arguments) {
          if (tuomeng::shell::ValidLink(arg)) {
            tuomeng::shell::Forward(search.found, pid, arg);
            break;
          }
        }
      }
      return;
    }
    ::Sleep(50);
  }
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  std::wstring profile;
  auto command_line_arguments = GetCommandLineArguments(&profile);
  const auto tag = WindowTag(profile);
  const UINT activate = ::RegisterWindowMessageW(L"TuoMeng.ActivateWindow");
  if (!activate) return EXIT_FAILURE;

  // Keep a named handle for the life of the runner, independent of the
  // installation path or version. No thread ever waits for mutex ownership.
  const auto name = MutexName(tag);
  ::SetLastError(ERROR_SUCCESS);
  HANDLE handle = ::CreateMutexW(nullptr, FALSE, name.c_str());
  const DWORD status = ::GetLastError();
  if (!handle) return EXIT_FAILURE;
  std::unique_ptr<void, decltype(&::CloseHandle)> guard(handle, &::CloseHandle);
  if (status == ERROR_ALREADY_EXISTS) {
    guard.reset();
    ActivateExistingWindow(tag, activate, command_line_arguments);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1120, 740);
  if (!window.Create(L"\u6258\u68A6", origin, size, tag)) {
    return EXIT_FAILURE;
  }
  if (!::SetPropW(window.GetHandle(), tag.c_str(), window.GetHandle())) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0) > 0) {
    if (msg.hwnd == window.GetHandle() && msg.message == activate) {
      ::ShowWindow(msg.hwnd, ::IsIconic(msg.hwnd) ? SW_RESTORE : SW_SHOW);
      ::SetForegroundWindow(msg.hwnd);
      continue;
    }
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (window.GetHandle()) ::RemovePropW(window.GetHandle(), tag.c_str());
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
