#include "playback_suppression.h"

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <wrl/client.h>
#include <process.h>

#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <utility>

#include "playback_filter.h"

namespace tuomeng {
namespace {

using Microsoft::WRL::ComPtr;
enum class State { off, starting, ready, unavailable };
std::atomic<State> state{State::off};
std::atomic<unsigned> reset_id{0};
std::atomic<ULONGLONG> last_mic{0};
std::atomic<ULONGLONG> opened{0};

// A bounded hand-off. The real-time microphone callback never waits, makes
// COM calls or allocates. Only a scalar gain travels back from the worker.
SRWLOCK queue_lock = SRWLOCK_INIT;
struct Exchange {
  AnalysisFrame frames[5]{};
  int count = 0;
  unsigned generation = 0;
  float gain = 1.0f;
  ULONGLONG updated = 0;
};
Exchange queue;
struct Worker {
  HANDLE wake = nullptr;
  HANDLE thread = nullptr;
  std::wstring endpoint;
  bool enabled = false;
  bool closing = false;
};
SRWLOCK request_lock = SRWLOCK_INIT;
Worker worker;

void ClearExchange() {
  AcquireSRWLockExclusive(&queue_lock);
  SecureZeroMemory(&queue, sizeof(queue));
  queue.gain = 1.0f;
  ReleaseSRWLockExclusive(&queue_lock);
}

bool ReadEndpoint(const std::wstring& requested, IMMDeviceEnumerator* devices,
                  ComPtr<IMMDevice>& endpoint,
                  std::wstring& id) {
  if (!requested.empty()) {
    id = requested;
    return SUCCEEDED(devices->GetDevice(id.c_str(), endpoint.GetAddressOf()));
  }
  if (FAILED(devices->GetDefaultAudioEndpoint(eRender, eConsole,
                                               endpoint.GetAddressOf()))) {
    return false;
  }
  LPWSTR raw = nullptr;
  if (FAILED(endpoint->GetId(&raw)) || raw == nullptr) return false;
  id = raw;
  CoTaskMemFree(raw);
  return true;
}

// Native mixer output can be float, packed signed PCM or multichannel.
// Reject unknown layouts rather than guessing at their bytes.
struct Format {
  int channels = 0;
  int rate = 0;
  int bytes = 0;
  bool floating = false;

  bool Parse(const WAVEFORMATEX& fmt) {
    DWORD tag = fmt.wFormatTag;
    if (tag == WAVE_FORMAT_EXTENSIBLE) {
      if (fmt.cbSize < sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) {
        return false;
      }
      const auto& ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE&>(fmt);
      tag = ext.SubFormat.Data1;
      const GUID standard = {tag, 0, 0x0010,
          {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
      if (!IsEqualGUID(ext.SubFormat, standard)) return false;
    }
    channels = fmt.nChannels;
    rate = static_cast<int>(fmt.nSamplesPerSec);
    bytes = fmt.wBitsPerSample / 8;
    floating = tag == WAVE_FORMAT_IEEE_FLOAT;
    return channels >= 1 && channels <= 16 && rate >= 8000 && rate <= 384000 &&
           fmt.nBlockAlign == channels * bytes && fmt.wBitsPerSample % 8 == 0 &&
           ((floating && bytes == 4) ||
            (tag == WAVE_FORMAT_PCM && bytes >= 2 && bytes <= 4));
  }

  float Mono(const BYTE* frame) const {
    float sum = 0.0f;
    for (int i = 0; i < channels; ++i, frame += bytes) {
      if (floating) {
        float sample;
        std::memcpy(&sample, frame, sizeof(sample));
        if (std::isfinite(sample)) sum += sample;
      } else {
        // Windows is little-endian. Left-align packed PCM for sign extension.
        int32_t value = 0;
        std::memcpy(reinterpret_cast<BYTE*>(&value) + 4 - bytes, frame,
                    static_cast<size_t>(bytes));
        sum += static_cast<float>(value) / 2147483648.0f;
      }
    }
    return sum / static_cast<float>(channels);
  }
};

struct Analysis {
  static constexpr ULONGLONG kTailMs = PlaybackFilter::kTailMs;
  PlaybackFilter filter;
  AnalysisSampler sampler;
  ULONGLONG last_packet = 0;
  unsigned generation = 0;

  void Reset() {
    SecureZeroMemory(&filter, sizeof(filter));
    filter = PlaybackFilter{};
    sampler = AnalysisSampler{};
    last_packet = 0;
    generation = reset_id.load();
    ClearExchange();
  }

  void Update() {
    AnalysisFrame pending[5]{};
    AcquireSRWLockExclusive(&queue_lock);
    const int count = queue.count;
    std::copy_n(queue.frames, count, pending);
    queue.count = 0;
    ReleaseSRWLockExclusive(&queue_lock);
    if (!count) return;
    float gain = 1.0f;
    const auto elapsed = GetTickCount64() - last_packet;
    if (last_packet && elapsed <= kTailMs) {
      filter.AdvanceIdle(static_cast<int>(elapsed));
      for (int i = 0; i < count; ++i) gain = filter.Analyze(pending[i]);
    }
    SecureZeroMemory(pending, sizeof(pending));
    AcquireSRWLockExclusive(&queue_lock);
    queue.gain = gain;
    queue.generation = generation;
    queue.updated = GetTickCount64();
    ReleaseSRWLockExclusive(&queue_lock);
  }
};

bool Stopping(DWORD timeout = 0) {
  return WaitForSingleObject(worker.wake, timeout) != WAIT_TIMEOUT;
}

void PublishState(State value) {
  AcquireSRWLockShared(&request_lock);
  if (!Stopping()) state.store(value);
  ReleaseSRWLockShared(&request_lock);
}

// Capture only a render endpoint in shared loopback mode. Never create a
// WebRTC stream/track, write a file, adjust a device or touch session volume.
void FollowOutput(const std::wstring& requested) {
  ComPtr<IMMDeviceEnumerator> devices;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                              CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(devices.GetAddressOf())))) return;
  ComPtr<IMMDevice> device;
  std::wstring current;
  if (!ReadEndpoint(requested, devices.Get(), device, current)) return;
  ComPtr<IAudioClient> audio;
  if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER,
                              nullptr, reinterpret_cast<void**>(audio.GetAddressOf())))) return;
  WAVEFORMATEX* raw = nullptr;
  if (FAILED(audio->GetMixFormat(&raw)) || !raw) return;
  const std::unique_ptr<WAVEFORMATEX, decltype(&CoTaskMemFree)> mix(raw, &CoTaskMemFree);
  Format format;
  if (!format.Parse(*mix) || Stopping()) return;
  if (FAILED(audio->Initialize(AUDCLNT_SHAREMODE_SHARED,
                               AUDCLNT_STREAMFLAGS_LOOPBACK, 800000, 0,
                               mix.get(), nullptr))) return;
  ComPtr<IAudioCaptureClient> capture;
  if (FAILED(audio->GetService(IID_PPV_ARGS(capture.GetAddressOf()))) ||
      Stopping() || FAILED(audio->Start())) return;
  Analysis analysis;
  analysis.Reset();
  opened.store(GetTickCount64());
  PublishState(State::ready);
  ULONGLONG check = GetTickCount64();
  bool valid = true;
  while (valid && !Stopping(7)) {
    const auto now = GetTickCount64();
    if (requested.empty() && now - check >= 1000) {
      ComPtr<IMMDevice> next;
      std::wstring next_id;
      if (!ReadEndpoint(requested, devices.Get(), next, next_id) ||
          next_id != current) break;
      check = now;
    }
    if (analysis.generation != reset_id.load()) analysis.Reset();
    for (int n = 0; n < 8 && !Stopping(); ++n) {
      BYTE* samples = nullptr;
      UINT32 frames = 0;
      DWORD flags = 0;
      const HRESULT hr = capture->GetBuffer(&samples, &frames, &flags, nullptr, nullptr);
      if (hr == AUDCLNT_S_BUFFER_EMPTY) break;
      if (FAILED(hr)) {
        valid = false;
        break;
      }
      if (now - analysis.last_packet > Analysis::kTailMs) {
        analysis.Reset();
      } else if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
        // Resume of a silent mixer does not invalidate audio still queued at
        // the speaker. Discard only a partially integrated render sample.
        analysis.sampler = AnalysisSampler{};
      }
      if (Stopping() || frames > static_cast<UINT32>(format.rate / 5)) {
        valid = false;
      } else {
        const bool silent = !samples || (flags & AUDCLNT_BUFFERFLAGS_SILENT);
        for (UINT32 i = 0; i < frames; ++i) {
          const float value = silent ? 0.0f : format.Mono(samples + i * mix->nBlockAlign);
          analysis.sampler.Push(value, format.rate, [&](float output) {
            analysis.filter.Reference(output);
          });
        }
        analysis.last_packet = now;
      }
      if (FAILED(capture->ReleaseBuffer(frames))) valid = false;
      if (!valid) break;
    }
    if (valid) analysis.Update();
  }
  PublishState(State::unavailable);
  SecureZeroMemory(&analysis, sizeof(analysis));
  ClearExchange();
  audio->Stop();
}

unsigned __stdcall Run(void*) {
  const HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  for (;;) {
    AcquireSRWLockExclusive(&request_lock);
    const bool closing = worker.closing;
    const bool enabled = worker.enabled;
    const auto endpoint = worker.endpoint;
    ResetEvent(worker.wake);
    ReleaseSRWLockExclusive(&request_lock);
    if (closing) break;
    if (!enabled) {
      // A muted call owns no WASAPI client, samples, or polling timer.
      WaitForSingleObject(worker.wake, INFINITE);
      continue;
    }
    if (SUCCEEDED(hr) && !Stopping()) FollowOutput(endpoint);
    PublishState(State::unavailable);
    Stopping(900);
  }
  if (SUCCEEDED(hr)) CoUninitialize();
  return 0;
}
}  // namespace

void ResetPlaybackAnalysis() {
  ++reset_id;
  last_mic.store(0);
}

void SuppressPlayback(int frames, int capacity, float* samples) {
  // This state belongs only to the WebRTC capture thread.
  static float previous = 1.0f;
  static unsigned generation = 0;
  if (state.load() != State::ready || !samples || frames > capacity ||
      frames < 80 || frames > 3840) {
    previous = 1.0f;
    return;
  }
  last_mic.store(GetTickCount64());
  const unsigned current = reset_id.load();
  if (generation != current) {
    previous = 1.0f;
    generation = current;
  }
  AnalysisFrame frame{};
  int index = 0;
  AnalysisSampler sampler;
  for (int i = 0; i < frames; ++i) {
    sampler.Push(samples[i], frames * 100, [&](float value) {
      if (index < 40) frame[index++] = value;
    });
  }
  float target = 1.0f;
  if (TryAcquireSRWLockExclusive(&queue_lock)) {
    if (state.load() == State::ready && queue.count < 5 && current == reset_id.load()) {
      queue.frames[queue.count++] = frame;
      if (current == queue.generation && GetTickCount64() - queue.updated < 60) {
        target = queue.gain;
      }
    }
    ReleaseSRWLockExclusive(&queue_lock);
  }
  if (previous == 1.0f && target == 1.0f) return;
  const float step = (target - previous) / static_cast<float>(frames);
  for (int i = 0; i < frames; ++i) {
    samples[i] *= previous + step * static_cast<float>(i + 1);
  }
  previous = target;
}

const char* PlaybackSuppressionStatus() {
  switch (state.load()) {
    case State::starting: return "starting";
    case State::ready: {
      const auto now = GetTickCount64();
      const auto mic = last_mic.load();
      if (mic && now - mic < 1000) return "ready";
      return now - opened.load() < 1000 ? "starting" : "unavailable";
    }
    case State::unavailable: return "unavailable";
    default: return "off";
  }
}

void StopPlaybackSuppression() {
  AcquireSRWLockExclusive(&request_lock);
  worker.closing = true;
  worker.enabled = false;
  if (worker.wake) SetEvent(worker.wake);
  state.store(State::off);
  ResetPlaybackAnalysis();
  ReleaseSRWLockExclusive(&request_lock);
  if (worker.thread) {
    // Only runner destruction waits for the worker. Mute and channel
    // changes must never block the Flutter thread on a Bluetooth driver.
    WaitForSingleObject(worker.thread, INFINITE);
    CloseHandle(worker.thread);
  }
  if (worker.wake) CloseHandle(worker.wake);
  worker = Worker{};
  ClearExchange();
  state.store(State::off);
}

bool ConfigurePlaybackSuppression(bool enabled, const std::string& endpoint) {
  if (!enabled && !worker.thread) {
    state.store(State::off);
    return true;
  }
  std::wstring next;
  if (enabled && !endpoint.empty()) {
    if (endpoint.size() > 2048) return false;
    next.resize(endpoint.size());
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        endpoint.data(), static_cast<int>(endpoint.size()), next.data(),
        static_cast<int>(next.size()));
    if (length <= 0) return false;
    next.resize(static_cast<size_t>(length));
  }
  if (!worker.thread) {
    worker.wake = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (worker.wake) {
      worker.thread = reinterpret_cast<HANDLE>(
          _beginthreadex(nullptr, 0, Run, nullptr, 0, nullptr));
    }
    if (!worker.thread) {
      StopPlaybackSuppression();
      state.store(State::unavailable);
      return false;
    }
  }
  AcquireSRWLockExclusive(&request_lock);
  if (enabled != worker.enabled || next != worker.endpoint) {
    worker.enabled = enabled;
    worker.endpoint = std::move(next);
    state.store(enabled ? State::starting : State::off);
    ResetPlaybackAnalysis();
    ClearExchange();
    SetEvent(worker.wake);
  }
  ReleaseSRWLockExclusive(&request_lock);
  return true;
}
}  // namespace tuomeng
