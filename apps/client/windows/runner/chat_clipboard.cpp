#include "chat_clipboard.h"

#include <shellapi.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <utility>

#include "chat_clipboard_data.h"

namespace tuomeng::paste {
namespace {
using Microsoft::WRL::ComPtr;
using Bytes = std::vector<uint8_t>;

struct Snapshot {
  std::vector<std::wstring> paths;
  Bytes image;
  bool dib = false;
};

struct CloseClipboardOnExit {
  ~CloseClipboardOnExit() { ::CloseClipboard(); }
};

struct LockedBytes {
  HGLOBAL handle;
  const uint8_t* data;
  explicit LockedBytes(HGLOBAL h)
      : handle(h), data(static_cast<const uint8_t*>(::GlobalLock(h))) {}
  ~LockedBytes() { if (data) ::GlobalUnlock(handle); }
};

const char* SnapshotClipboard(DWORD sequence, Snapshot& snapshot) {
  if (!::OpenClipboard(nullptr)) return "unavailable";
  const CloseClipboardOnExit close{};
  if (::GetClipboardSequenceNumber() != sequence) return "unavailable";
  // Explorer can also supply a thumbnail. Prefer the original files.
  if (::IsClipboardFormatAvailable(CF_HDROP)) {
    auto drop = static_cast<HDROP>(::GetClipboardData(CF_HDROP));
    if (!drop) return "unavailable";
    const UINT count = ::DragQueryFileW(drop, 0xffffffffu, nullptr, 0);
    if (!count) return "unsupported";
    if (count > kFileCount) return "too_many";
    for (UINT i = 0; i < count; ++i) {
      const UINT n = ::DragQueryFileW(drop, i, nullptr, 0);
      if (!n || n >= 32767) return "unsupported";
      std::wstring path(n + 1, L'\0');
      if (::DragQueryFileW(drop, i, path.data(), n + 1) != n) return "unavailable";
      path.resize(n);
      if (!LocalPath(path)) return "unsupported";
      snapshot.paths.emplace_back(std::move(path));
    }
    return nullptr;
  }

  const UINT png = ::RegisterClipboardFormatW(L"PNG");
  const UINT formats[] = {png, CF_DIBV5, CF_DIB};
  const char* error = nullptr;  // Ordinary text is handled by Flutter.
  for (const auto format : formats) {
    if (!format || !::IsClipboardFormatAvailable(format)) continue;
    HGLOBAL handle = ::GetClipboardData(format);
    if (!handle) {
      error = "unavailable";
      continue;
    }
    size_t size = ::GlobalSize(handle);
    const LockedBytes locked(handle);
    if (!locked.data || !size) {
      error = "unavailable";
      continue;
    }
    snapshot.dib = format != png;
    if (snapshot.dib) {
      Dib layout;
      error = layout.Parse(locked.data, size);
      if (!error) size = layout.offset + layout.height * layout.stride;
    } else {
      error = PngSize(locked.data, size, size);
    }
    if (!error) {
      snapshot.image.assign(locked.data, locked.data + size);
      return nullptr;
    }
    if (std::string(error) == "too_large") return error;
  }
  return error;
}

// Encode one scanline at a time so a 4K screenshot never needs a second
// full-size RGB raster. The clipboard is closed before invoking any codecs.
const char* EncodeDib(const Bytes& input, Bytes& output) {
  Dib dib;
  if (auto err = dib.Parse(input.data(), input.size())) return err;
  ComPtr<IWICImagingFactory> factory;
  ComPtr<IStream> stream;
  ComPtr<IWICBitmapEncoder> encoder;
  ComPtr<IWICBitmapFrameEncode> frame;
  WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(factory.GetAddressOf()))) ||
      FAILED(::CreateStreamOnHGlobal(nullptr, TRUE, stream.GetAddressOf())) ||
      FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr,
                                    encoder.GetAddressOf())) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
      FAILED(encoder->CreateNewFrame(frame.GetAddressOf(), nullptr)) ||
      FAILED(frame->Initialize(nullptr)) ||
      FAILED(frame->SetSize(dib.width, dib.height)) ||
      FAILED(frame->SetPixelFormat(&format)) ||
      !IsEqualGUID(format, GUID_WICPixelFormat24bppBGR)) return "unavailable";
  const UINT stride = dib.width * 3;
  Bytes row(stride);
  STATSTG info{};
  for (UINT y = 0; y < dib.height; ++y) {
    dib.BgrRow(input.data(), y, row.data());
    if (FAILED(frame->WritePixels(1, stride, stride, row.data()))) return "unavailable";
    if (y % 64 == 63) {
      if (FAILED(stream->Stat(&info, STATFLAG_NONAME))) return "unavailable";
      if (info.cbSize.QuadPart > kFileBytes) return "too_large";
    }
  }
  if (FAILED(frame->Commit()) || FAILED(encoder->Commit()) ||
      FAILED(stream->Stat(&info, STATFLAG_NONAME))) return "unavailable";
  if (auto err = CheckSize(0, 0, info.cbSize.QuadPart)) return err;
  if (FAILED(stream->Seek(LARGE_INTEGER{}, STREAM_SEEK_SET, nullptr))) return "unavailable";
  output.resize(info.cbSize.LowPart);
  ULONG read = 0;
  if (FAILED(stream->Read(output.data(), info.cbSize.LowPart, &read)) ||
      read != info.cbSize.LowPart) return "unavailable";
  size_t actual = 0;
  if (auto err = PngSize(output.data(), output.size(), actual)) return err;
  output.resize(actual);
  return nullptr;
}

const char* ReadFileBytes(const std::wstring& path, size_t count,
                          size_t total, File& file) {
  if (!LocalPath(path)) return "unsupported";
  const UINT drive = ::GetDriveTypeW(path.substr(0, 3).c_str());
  if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE) return "unsupported";
  // Do not traverse junctions, follow links or trigger cloud hydration.
  constexpr DWORD skip = FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE |
                         FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS;
  for (size_t i = 3;; ++i) {
    if (i != path.size() && path[i] != L'\\') continue;
    const DWORD attrs = ::GetFileAttributesW(path.substr(0, i).c_str());
    if (attrs == INVALID_FILE_ATTRIBUTES) return "unavailable";
    if (attrs & skip) return "unsupported";
    if (i == path.size()) {
      if (attrs & FILE_ATTRIBUTE_DIRECTORY) return "unsupported";
      break;
    }
  }
  const auto name = path.substr(path.rfind(L'\\') + 1);
  const int n = ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name.c_str(),
      -1, nullptr, 0, nullptr, nullptr);
  if (n <= 1 || n > 241) return "unsupported";
  file.name.resize(static_cast<size_t>(n));
  if (::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name.c_str(), -1,
      file.name.data(), n, nullptr, nullptr) != n) return "unsupported";
  file.name.pop_back();
  HANDLE raw = ::CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
      OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (raw == INVALID_HANDLE_VALUE) return "unavailable";
  const std::unique_ptr<void, decltype(&::CloseHandle)> handle(raw, &::CloseHandle);
  BY_HANDLE_FILE_INFORMATION info{};
  if (::GetFileType(raw) != FILE_TYPE_DISK ||
      !::GetFileInformationByHandle(raw, &info)) return "unavailable";
  if (info.dwFileAttributes & (skip | FILE_ATTRIBUTE_DIRECTORY)) return "unsupported";
  const uint64_t bytes = (uint64_t{info.nFileSizeHigh} << 32) | info.nFileSizeLow;
  if (auto err = CheckSize(count, total, bytes)) return err;
  file.bytes.resize(info.nFileSizeLow);
  DWORD read = 0;
  if (!::ReadFile(raw, file.bytes.data(), info.nFileSizeLow, &read, nullptr) ||
      read != info.nFileSizeLow) return "unavailable";
  return nullptr;
}

const char* Collect(Request& request) {
  Snapshot snapshot;
  if (auto err = SnapshotClipboard(request.sequence, snapshot)) return err;
  size_t total = 0;
  for (const auto& path : snapshot.paths) {
    File file;
    if (auto err = ReadFileBytes(path, request.files.size(), total, file)) return err;
    total += file.bytes.size();
    request.files.emplace_back(std::move(file));
  }
  if (!snapshot.image.empty()) {
    File screenshot{"screenshot.png", {}};
    if (snapshot.dib) {
      if (auto err = EncodeDib(snapshot.image, screenshot.bytes)) return err;
    } else {
      screenshot.bytes = std::move(snapshot.image);
    }
    request.files.emplace_back(std::move(screenshot));
  }
  return nullptr;
}

DWORD WINAPI Run(void* opaque) {
  const std::unique_ptr<std::shared_ptr<Request>> holder(
      static_cast<std::shared_ptr<Request>*>(opaque));
  auto& request = **holder;
  const HRESULT init = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  request.error = SUCCEEDED(init) ? Collect(request) : "unavailable";
  if (SUCCEEDED(init)) ::CoUninitialize();
  request.ready.store(true);
  ::PostMessageW(request.window, kComplete, 0, 0);
  return 0;
}
}  // namespace

std::shared_ptr<Request> Read(HWND window) {
  auto request = std::make_shared<Request>();
  request->window = window;
  request->sequence = ::GetClipboardSequenceNumber();
  auto* work = new std::shared_ptr<Request>(request);
  if (!::QueueUserWorkItem(Run, work, WT_EXECUTEDEFAULT)) {
    delete work;
    return {};
  }
  return request;
}
}  // namespace tuomeng::paste
