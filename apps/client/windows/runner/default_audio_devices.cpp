#include "default_audio_devices.h"

#include <windows.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>

#include <memory>
#include <utility>

namespace {

using Microsoft::WRL::ComPtr;

std::optional<std::string> ReadEndpointId(IMMDeviceEnumerator& enumerator,
                                          EDataFlow flow) {
  ComPtr<IMMDevice> device;
  HRESULT hr = enumerator.GetDefaultAudioEndpoint(
      flow, eConsole, device.GetAddressOf());
  if (hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) {
    hr = enumerator.GetDefaultAudioEndpoint(
        flow, eMultimedia, device.ReleaseAndGetAddressOf());
  }
  if (hr == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) return std::string{};
  if (FAILED(hr) || !device) return std::nullopt;

  // WebRTC M150 uses IMMDevice::GetId as the UTF-8 recording/playout GUID.
  // flutter_webrtc exposes that GUID as deviceId. Keep the entire opaque ID:
  // two endpoints can have the same friendly name.
  LPWSTR raw_id = nullptr;
  hr = device->GetId(&raw_id);
  const std::unique_ptr<wchar_t, decltype(&::CoTaskMemFree)> id(
      raw_id, &::CoTaskMemFree);
  if (FAILED(hr) || !id) return std::nullopt;

  const int size = ::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, id.get(),
                                         -1, nullptr, 0, nullptr, nullptr);
  if (size <= 1) return std::nullopt;
  std::string utf8(static_cast<size_t>(size), '\0');
  if (::WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, id.get(), -1,
                            utf8.data(), size, nullptr, nullptr) != size) {
    return std::nullopt;
  }
  utf8.pop_back();  // Remove only the trailing null included by the -1 length.
  return utf8;
}

}  // namespace

std::optional<DefaultAudioDevices> ReadDefaultAudioDevices() {
  ComPtr<IMMDeviceEnumerator> enumerator;
  const HRESULT hr = ::CoCreateInstance(
      __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
      IID_PPV_ARGS(enumerator.GetAddressOf()));
  if (FAILED(hr) || !enumerator) return std::nullopt;

  auto input = ReadEndpointId(*enumerator.Get(), eCapture);
  auto output = ReadEndpointId(*enumerator.Get(), eRender);
  if (!input || !output) return std::nullopt;
  return DefaultAudioDevices{std::move(*input), std::move(*output)};
}
