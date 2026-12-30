#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <windows.h>

#include <iostream>
#include <string_view>

namespace {

// Match Dart String.trim (Unicode White_Space plus the byte order mark).
std::wstring_view Trim(std::wstring_view text) {
  constexpr wchar_t whitespace[] =
      L" \t\r\n\f\v\x0085\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005"
      L"\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF";
  const auto first = text.find_first_not_of(whitespace);
  if (first == std::wstring_view::npos) return {};
  return text.substr(first, text.find_last_not_of(whitespace) - first + 1);
}

// Keep this in sync with parseProfileArg and sanitizeProfileId. Dart's
// non-Unicode regexp replaces one UTF-16 code unit at a time.
std::wstring ProfileFromArgs(int argc, wchar_t** argv) {
  constexpr std::wstring_view prefix = L"--profile=";
  std::wstring_view value;
  for (int i = 1; i < argc; ++i) {
    const auto arg = Trim(argv[i]);
    if (arg.substr(0, prefix.size()) == prefix) {
      value = Trim(arg.substr(prefix.size()));
      break;
    }
    if (arg == L"--profile" && i + 1 < argc) {
      value = Trim(argv[i + 1]);
      break;
    }
  }
  if (value.empty() || value == L"." || value == L"..") return L"default";

  std::wstring profile(value.substr(0, 32));
  for (auto& ch : profile) {
    if (!(ch >= L'a' && ch <= L'z') && !(ch >= L'A' && ch <= L'Z') &&
        !(ch >= L'0' && ch <= L'9') && ch != L'.' && ch != L'-' &&
        ch != L'_') {
      ch = L'_';
    }
  }
  return profile;
}

}  // namespace

void CreateAndAttachConsole() {
  if (::AllocConsole()) {
    FILE *unused;
    if (freopen_s(&unused, "CONOUT$", "w", stdout)) {
      _dup2(_fileno(stdout), 1);
    }
    if (freopen_s(&unused, "CONOUT$", "w", stderr)) {
      _dup2(_fileno(stdout), 2);
    }
    std::ios::sync_with_stdio();
    FlutterDesktopResyncOutputStreams();
  }
}

std::vector<std::string> GetCommandLineArguments(std::wstring* profile) {
  // Convert the UTF-16 command line arguments to UTF-8 for the Engine to use.
  int argc;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    *profile = L"default";
    return std::vector<std::string>();
  }

  *profile = ProfileFromArgs(argc, argv);
  std::vector<std::string> command_line_arguments;

  // Skip the first argument as it's the binary name.
  for (int i = 1; i < argc; i++) {
    command_line_arguments.push_back(Utf8FromUtf16(argv[i]));
  }

  ::LocalFree(argv);

  return command_line_arguments;
}

std::string Utf8FromUtf16(const wchar_t* utf16_string) {
  if (utf16_string == nullptr) {
    return std::string();
  }
  // First, find the length of the string with a safe upper bound (CWE-126).
  // UNICODE_STRING_MAX_CHARS (32767) is the maximum length of a UNICODE_STRING.
  int input_length = static_cast<int>(wcsnlen(utf16_string, UNICODE_STRING_MAX_CHARS));
  // Now use that bounded length to determine the required buffer size.
  // When an explicit length is passed, WideCharToMultiByte does not include
  // the null terminator in its returned size.
  int target_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      input_length, nullptr, 0, nullptr, nullptr);
  std::string utf8_string;
  if (target_length == 0 || static_cast<size_t>(target_length) > utf8_string.max_size()) {
    return utf8_string;
  }
  utf8_string.resize(target_length);
  int converted_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string,
      input_length, utf8_string.data(), target_length, nullptr, nullptr);
  if (converted_length == 0) {
    return std::string();
  }
  return utf8_string;
}
