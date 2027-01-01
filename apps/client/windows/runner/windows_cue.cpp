#include "windows_cue.h"

#include <algorithm>
#include <cstring>
#include <process.h>
#include <utility>
#include <windows.h>

#include "wasapi_audio.h"

namespace tuomeng {
namespace {
using Microsoft::WRL::ComPtr;

SRWLOCK lock = SRWLOCK_INIT;
std::wstring selected;
std::vector<uint8_t> pending;
HANDLE wake = nullptr, thread = nullptr;
bool closing = false;

void Render(const std::wstring& endpoint, const std::vector<uint8_t>& pcm) {
  ComPtr<IMMDeviceEnumerator> devices;
  ComPtr<IMMDevice> output;
  ComPtr<IAudioRenderClient> render;
  SharedAudio sink;
  UINT32 capacity = 0;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
          CLSCTX_INPROC_SERVER, IID_PPV_ARGS(devices.GetAddressOf()))) ||
      FAILED(endpoint.empty() ?
        devices->GetDefaultAudioEndpoint(eRender, eConsole, output.GetAddressOf()) :
        devices->GetDevice(endpoint.c_str(), output.GetAddressOf())) ||
      !sink.Open(output.Get()) || FAILED(sink.client->GetBufferSize(&capacity)) ||
      FAILED(sink.client->GetService(IID_PPV_ARGS(render.GetAddressOf())))) return;
  UINT32 offset = 0;
  const auto count = static_cast<UINT32>(pcm.size() / 2);
  const HANDLE signals[] = {wake, sink.event.handle};
  while (true) {
    UINT32 padding = 0;
    if (FAILED(sink.client->GetCurrentPadding(&padding)) || padding > capacity) return;
    const auto take = std::min(count - offset, capacity - padding);
    if (take) {
      BYTE* buffer = nullptr;
      if (FAILED(render->GetBuffer(take, &buffer))) return;
      std::memcpy(buffer, pcm.data() + offset * 2, take * 2);
      if (FAILED(render->ReleaseBuffer(take, 0))) return;
      offset += take;
    } else if (padding == 0) return;
    if (!sink.running && !sink.Begin()) return;
    if (WaitForMultipleObjects(2, signals, FALSE, 500) != WAIT_OBJECT_0 + 1) return;
  }
}

unsigned __stdcall Worker(void*) {
  const HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  while (WaitForSingleObject(wake, INFINITE) == WAIT_OBJECT_0) {
    AcquireSRWLockExclusive(&lock);
    ResetEvent(wake);
    const bool stop = closing;
    std::vector<uint8_t> clip;
    clip.swap(pending);
    const auto output = selected;
    ReleaseSRWLockExclusive(&lock);
    if (stop) break;
    if (SUCCEEDED(hr) && !clip.empty()) Render(output, clip);
  }
  if (SUCCEEDED(hr)) CoUninitialize();
  return 0;
}

}  // namespace

void SelectCueOutput(const char* endpoint) {
  const auto output = endpoint ? EndpointId(endpoint) : std::wstring{};
  AcquireSRWLockExclusive(&lock);
  if (output != selected && wake) SetEvent(wake);
  selected = output;
  ReleaseSRWLockExclusive(&lock);
}

bool PlayCue(const std::vector<uint8_t>& wav) {
  // Bundled effects are 48-kHz mono PCM16. Accept ancillary RIFF chunks.
  if (wav.size() < 44 || wav.size() > 384000 ||
      std::memcmp(wav.data(), "RIFF", 4) ||
      std::memcmp(wav.data() + 8, "WAVEfmt ", 8)) return false;
  const unsigned char fmt[] = {1,0,1,0,128,187,0,0,0,119,1,0,2,0,16,0};
  if (std::memcmp(wav.data() + 20, fmt, sizeof(fmt))) return false;
  for (size_t i = 12; i + 8 <= wav.size();) {
    uint32_t bytes = 0;
    std::memcpy(&bytes, wav.data() + i + 4, 4);
    if (bytes > wav.size() - i - 8) return false;
    if (!std::memcmp(wav.data() + i, "data", 4) && bytes && !(bytes & 1)) {
      if (!wake) wake = CreateEventW(nullptr, TRUE, FALSE, nullptr);
      if (wake && !thread) thread = reinterpret_cast<HANDLE>(
          _beginthreadex(nullptr, 0, Worker, nullptr, 0, nullptr));
      if (!thread) return false;
      AcquireSRWLockExclusive(&lock);
      pending.assign(wav.data() + i + 8, wav.data() + i + 8 + bytes);
      SetEvent(wake);
      ReleaseSRWLockExclusive(&lock);
      return true;
    }
    i += 8 + bytes + (bytes & 1);
  }
  return false;
}

void StopCues() {
  AcquireSRWLockExclusive(&lock);
  closing = true;
  if (wake) SetEvent(wake);
  ReleaseSRWLockExclusive(&lock);
  if (thread) {
    WaitForSingleObject(thread, INFINITE);
    CloseHandle(thread);
    thread = nullptr;
  }
  if (wake) CloseHandle(wake);
  wake = nullptr;
  closing = false;
  pending.clear();
}

}  // namespace tuomeng
