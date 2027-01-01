#pragma once

#include <windows.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#include <cstdint>
#include <string>

namespace tuomeng {

struct AudioEvent {
  HANDLE handle = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  AudioEvent() = default;
  AudioEvent(const AudioEvent&) = delete;
  AudioEvent& operator=(const AudioEvent&) = delete;
  ~AudioEvent() { if (handle) CloseHandle(handle); }
};

inline void KeepAudioLevel(IAudioClient* audio) {
  Microsoft::WRL::ComPtr<IAudioSessionControl> session;
  Microsoft::WRL::ComPtr<IAudioSessionControl2> controls;
  if (SUCCEEDED(audio->GetService(IID_PPV_ARGS(session.GetAddressOf()))) &&
      SUCCEEDED(session.As(&controls))) {
    // Only opt our own session out. Never touch other applications or the
    // system-wide communication/volume preferences.
    controls->SetDuckingPreference(TRUE);
  }
}

inline std::wstring EndpointId(const std::string& value) {
  if (value.empty() || value.size() > 2048) return {};
  std::wstring out(value.size(), L'\0');
  const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      value.data(), static_cast<int>(value.size()), out.data(),
      static_cast<int>(out.size()));
  if (length <= 0) return {};
  out.resize(static_cast<size_t>(length));
  return out;
}

// Both the call and the local microphone check negotiate the very same
// high-quality shared-mode downmix/resampler, including stereo USB mics.
struct SharedAudio {
  AudioEvent event;
  Microsoft::WRL::ComPtr<IAudioClient> client;
  bool running = false;

  bool Open(IMMDevice* endpoint, WAVEFORMATEX* requested = nullptr) {
    WAVEFORMATEX mono{WAVE_FORMAT_PCM, 1, 48000, 96000, 2, 16, 0};
    const DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                        AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY |
                        AUDCLNT_STREAMFLAGS_EVENTCALLBACK;
    if (!event.handle || FAILED(endpoint->Activate(__uuidof(IAudioClient),
        CLSCTX_INPROC_SERVER, nullptr, reinterpret_cast<void**>(client.GetAddressOf()))) ||
        FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 0, 0,
                                  requested ? requested : &mono, nullptr)) ||
        FAILED(client->SetEventHandle(event.handle))) return false;
    KeepAudioLevel(client.Get());
    return true;
  }

  bool Begin() { running = SUCCEEDED(client->Start()); return running; }
  ~SharedAudio() { if (running) client->Stop(); }
};

}  // namespace tuomeng
