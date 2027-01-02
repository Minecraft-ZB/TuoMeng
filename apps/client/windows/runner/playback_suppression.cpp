#include "playback_suppression.h"

#include <windows.h>
#include <initguid.h>
#include <audioclient.h>
#include "wasapi_audio.h"
#include "audio_route.h"
#include <cfgmgr32.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <propsys.h>
#include <wrl/client.h>
#include <process.h>

#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>
#include <new>
#include <type_traits>
#include <utility>

#include "playback_pipeline.h"
#include "echo_trace.h"

namespace tuomeng {
namespace {

using Microsoft::WRL::ComPtr;
enum class State { off, starting, ready, headphones, unavailable };
std::atomic<State> state{State::off};
std::atomic<unsigned> reset_id{0};
std::atomic<EchoMode> last_mode{EchoMode::speaker};

struct Worker {
  HANDLE wake = nullptr;
  HANDLE thread = nullptr;
  std::wstring endpoint;
  std::string preference;
  bool enabled = false;
  bool closing = false;
};
SRWLOCK request_lock = SRWLOCK_INIT;
Worker worker;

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

}  // namespace

// Honor manual overrides before consulting the endpoint and Bluetooth class.
EchoMode SelectMode(const std::string& pref, IMMDevice* device,
                    const std::wstring& id) {
  if (pref == "headphones") return EchoMode::headphones;
  if (pref == "speaker") return EchoMode::speaker;
  if (pref == "bluetooth") return EchoMode::bluetooth;
  auto instance = std::wstring(L"SWD\\MMDEVAPI\\") + id;
  DEVINST node = 0;
  bool bluetooth = false;
  unsigned cod = 0;
  std::wstring model;
  if (CM_Locate_DevNodeW(&node, instance.data(), CM_LOCATE_DEVNODE_NORMAL) == CR_SUCCESS) {
    for (int i = 0; i < 5; ++i) {
      DEVINST parent = 0;
      if (CM_Get_Parent(&parent, node, 0) != CR_SUCCESS) break;
      wchar_t key[MAX_DEVICE_ID_LEN]{};
      if (CM_Get_Device_IDW(parent, key, MAX_DEVICE_ID_LEN, 0) != CR_SUCCESS) break;
      if (_wcsnicmp(key, L"BTH", 3) == 0) {
        bluetooth = true;
        // DEVPKEY_Bluetooth_ClassOfDevice, including endpoints whose PnP
        // ID belongs to a service profile rather than a DEV_ parent.
        static constexpr DEVPROPKEY class_key = {
            {0x2bd67d8b, 0x8beb, 0x48d5,
             {0x87, 0xe0, 0x6c, 0xda, 0x34, 0x28, 0x04, 0x0a}}, 10};
        DEVPROPTYPE type = 0;
        ULONG size = sizeof(unsigned);
        unsigned value = 0;
        if (!cod && CM_Get_DevNode_PropertyW(parent, &class_key, &type,
            reinterpret_cast<PBYTE>(&value), &size, 0) == CR_SUCCESS &&
            type == DEVPROP_TYPE_UINT32) cod = value;
        wchar_t label[256]{};
        ULONG kind = 0;
        size = sizeof(label) - sizeof(wchar_t);
        if (model.empty() && CM_Get_DevNode_Registry_PropertyW(parent,
            CM_DRP_FRIENDLYNAME, &kind, label, &size, 0) == CR_SUCCESS &&
            kind == REG_SZ) model = label;
      }
      node = parent;
    }
  }
  ComPtr<IPropertyStore> properties;
  if (SUCCEEDED(device->OpenPropertyStore(STGM_READ, properties.GetAddressOf()))) {
    PROPVARIANT form{};
    const HRESULT hr = properties->GetValue(PKEY_AudioEndpoint_FormFactor, &form);
    const bool headphones = SUCCEEDED(hr) && form.vt == VT_UI4 &&
        (form.ulVal == Headphones || form.ulVal == Headset);
    PropVariantClear(&form);
    return OutputMode(bluetooth, cod, headphones, model);
  }
  return OutputMode(bluetooth, cod, false, model);
}

namespace {
const char* ModeName(EchoMode mode) {
  if (mode == EchoMode::bluetooth) return "bluetooth";
  if (mode == EchoMode::headphones) return "headphones";
  return "speaker";
}

double ClockScale() {
  LARGE_INTEGER hz{};
  QueryPerformanceFrequency(&hz);
  return 48000.0 / static_cast<double>(hz.QuadPart);
}

int64_t ClockNow(double scale) {
  LARGE_INTEGER tick{};
  QueryPerformanceCounter(&tick);
  return static_cast<int64_t>(static_cast<double>(tick.QuadPart) * scale);
}

// Created, published and scrubbed by the worker. Only the mic thread runs
// the adaptive filter. The UI sees scalars only. Counters expire when audio
// stops, even if the WASAPI stream is technically still open.
#ifdef TUOMENG_USE_APM
// A driver can re-open a stream with the same endpoint ID and unchanged
// playback settings. Reserve 0 for a transient miss, 1 for known-off.
uint64_t next_stream = 1;  // Written only by the loopback worker.
struct Session {
  const uint64_t stream = ++next_stream;
  EchoMode mode;
  PlaybackTimeline timeline;
  std::atomic<uint64_t> last_mic{0}, last_sound{0}, match{0}, overlap{0};
  std::atomic<int> delay{-1}, reduction{-1};
  Session(EchoMode choice, unsigned revision)
      : mode(choice), generation(revision) {}
#else
struct Session : PlaybackPipeline {
  Session(EchoMode choice, unsigned revision)
      : PlaybackPipeline(choice), generation(revision) {}
#endif
  unsigned generation;
  double scale = ClockScale();
  ULONGLONG opened = GetTickCount64();
};

SRWLOCK session_lock = SRWLOCK_INIT;
Session* active = nullptr;

// Exclusive access is only needed to install or retire a session. The
// microphone callback uses try-lock; it must never wait for an audio driver.
struct SessionRelease {
  void operator()(Session* session) const {
    AcquireSRWLockExclusive(&session_lock);
    if (active == session) active = nullptr;
    ReleaseSRWLockExclusive(&session_lock);
    static_assert(std::is_trivially_destructible_v<Session>);
    SecureZeroMemory(session, sizeof(*session));
    delete session;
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
void FollowOutput(const std::wstring& requested, const std::string& preference,
                  unsigned generation) {
  ComPtr<IMMDeviceEnumerator> devices;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                              CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(devices.GetAddressOf())))) return;
  ComPtr<IMMDevice> device;
  std::wstring current;
  if (!ReadEndpoint(requested, devices.Get(), device, current)) return;
  const EchoMode mode = SelectMode(preference, device.Get(), current);
  if (Stopping()) return;
  last_mode.store(mode);
  if (mode == EchoMode::headphones) {
    // Keep WebRTC's own processing. Do not open a loopback endpoint.
    PublishState(State::headphones);
    while (!Stopping(900) && generation == reset_id.load()) {
      if (!requested.empty()) continue;
      ComPtr<IMMDevice> next;
      std::wstring next_id;
      if (!ReadEndpoint(requested, devices.Get(), next, next_id) ||
          next_id != current) break;
    }
    return;
  }
  AudioEvent event;
  if (!event.handle) return;
  ComPtr<IAudioClient> audio;
  if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_INPROC_SERVER,
                              nullptr, reinterpret_cast<void**>(audio.GetAddressOf())))) return;
  WAVEFORMATEX* raw = nullptr;
  if (FAILED(audio->GetMixFormat(&raw)) || !raw) return;
  const std::unique_ptr<WAVEFORMATEX, decltype(&CoTaskMemFree)> mix(raw, &CoTaskMemFree);
  Format format;
  if (!format.Parse(*mix) || Stopping()) return;
  if (FAILED(audio->Initialize(AUDCLNT_SHAREMODE_SHARED,
                               AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                               0, 0, mix.get(), nullptr)) ||
      FAILED(audio->SetEventHandle(event.handle))) return;
  ComPtr<IAudioCaptureClient> capture;
  if (FAILED(audio->GetService(IID_PPV_ARGS(capture.GetAddressOf()))) ||
      Stopping() || FAILED(audio->Start())) return;
  std::unique_ptr<Session, SessionRelease> session(
      new (std::nothrow) Session(mode, generation));
  if (!session || Stopping()) {
    audio->Stop();
    return;
  }
  AcquireSRWLockExclusive(&session_lock);
  active = session.get();
  ReleaseSRWLockExclusive(&session_lock);
  PublishState(State::ready);
  ULONGLONG check = GetTickCount64();
  bool valid = true;
  const HANDLE signals[] = {worker.wake, event.handle};
  while (valid && generation == reset_id.load()) {
    const auto signal = WaitForMultipleObjects(2, signals, FALSE, 500);
    if (signal == WAIT_OBJECT_0 || signal == WAIT_FAILED) break;
    const auto now = GetTickCount64();
    if (requested.empty() && now - check >= 1000) {
      ComPtr<IMMDevice> next;
      std::wstring next_id;
      if (!ReadEndpoint(requested, devices.Get(), next, next_id) ||
          next_id != current) break;
      check = now;
    }
    if (signal == WAIT_TIMEOUT) continue;
    for (int n = 0; n < 32 && !Stopping(); ++n) {
      BYTE* samples = nullptr;
      UINT32 frames = 0;
      DWORD flags = 0;
      UINT64 position = 0;
      UINT64 time_100ns = 0;
      const HRESULT hr = capture->GetBuffer(&samples, &frames, &flags,
                                            &position, &time_100ns);
      if (hr == AUDCLNT_S_BUFFER_EMPTY) break;
      if (FAILED(hr)) {
        valid = false;
        break;
      }
      if (Stopping()) {
        valid = false;
      } else if (frames > static_cast<UINT32>(format.rate / 5)) {
        // Drop a stale packet after a scheduler stall without closing the
        // audio device or forgetting the learned acoustic path.
      } else {
        const int64_t tick = ClockNow(session->scale);
        // WASAPI returns the packet start in 100 ns units, not QPC ticks.
        int64_t first = static_cast<int64_t>(static_cast<double>(time_100ns) * 0.0048);
        if ((flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR) || !time_100ns ||
            std::abs(first - tick) > 12000) {
          first = tick - static_cast<int64_t>(frames) * 48000 / format.rate;
        }
        auto& timeline = session->timeline;
        timeline.Begin(first, format.rate, (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) != 0);
        const bool silent = !samples || (flags & AUDCLNT_BUFFERFLAGS_SILENT);
        for (UINT32 i = 0; i < frames; ++i) {
          timeline.Sample(silent ? 0.0f : format.Mono(samples + i * mix->nBlockAlign));
        }
        timeline.End();
      }
      if (FAILED(capture->ReleaseBuffer(frames))) valid = false;
      if (!valid) break;
    }
  }
  PublishState(State::unavailable);
  session.reset();
  audio->Stop();
}

unsigned __stdcall Run(void*) {
  const HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  for (;;) {
    AcquireSRWLockExclusive(&request_lock);
    const bool closing = worker.closing;
    const bool enabled = worker.enabled;
    const auto endpoint = worker.endpoint;
    const auto preference = worker.preference;
    const auto generation = reset_id.load();
    ResetEvent(worker.wake);
    ReleaseSRWLockExclusive(&request_lock);
    if (closing) break;
    if (!enabled) {
      // A muted call owns no WASAPI client, samples, or polling timer.
      WaitForSingleObject(worker.wake, INFINITE);
      continue;
    }
    if (SUCCEEDED(hr) && !Stopping()) FollowOutput(endpoint, preference, generation);
    if (generation != reset_id.load()) {
      PublishState(State::starting);
      continue;
    }
    PublishState(State::unavailable);
    Stopping(170);
  }
  if (SUCCEEDED(hr)) CoUninitialize();
  return 0;
}
}  // namespace

void ResetPlaybackAnalysis() {
  ++reset_id;
}

#ifdef TUOMENG_USE_APM
bool ProcessPlaybackFrame(PlaybackPipeline& pipeline, float* samples,
                          int64_t tick, bool* got_reference) {
  PlaybackTimeline::Block block{};
  unsigned generation = 0;
  const auto now = GetTickCount64();
  const auto status = state.load();
  pipeline.coverage = {};
  uint64_t stream = status == State::off || status == State::headphones ? 1 : 0;
  if (status == State::ready && TryAcquireSRWLockExclusive(&session_lock)) {
    if (active && active->generation == reset_id.load()) {
      generation = active->generation;
      stream = active->stream;
      pipeline.mode = active->mode;
      pipeline.coverage = active->timeline.Read(tick, pipeline.margin(), block);
      if (got_reference) *got_reference = true;
    }
    ReleaseSRWLockExclusive(&session_lock);
  }
  if (echo_trace.active()) pipeline.trace_reference = block;
  else pipeline.trace_reference.fill(0.f);
  pipeline.ObserveClock(tick, stream);
  const bool far_only = pipeline.ProcessBlock(480, samples, block, now);
  if (generation && TryAcquireSRWLockShared(&session_lock)) {
    if (active && active->generation == generation && active->stream == stream) {
      active->last_mic.store(now);
      active->last_sound.store(pipeline.last_sound.load());
      active->match.store(pipeline.match.load());
      active->overlap.store(pipeline.overlap.load());
      active->delay.store(pipeline.delay.load());
      active->reduction.store(pipeline.reduction.load());
    }
    ReleaseSRWLockShared(&session_lock);
  }
  return far_only;
}
#else
bool SuppressPlayback(int frames, int capacity, float* samples) {
  if (state.load() != State::ready || !samples || frames > capacity ||
      frames < 80 || frames > 960 || !TryAcquireSRWLockShared(&session_lock)) {
    return false;
  }
  const bool far_only = active && active->generation == reset_id.load() &&
      active->Process(frames, samples, ClockNow(active->scale), GetTickCount64());
  ReleaseSRWLockShared(&session_lock);
  return far_only;
}

#endif

PlaybackInfo ReadPlaybackInfo() {
  const auto selected = ModeName(last_mode.load());
  switch (state.load()) {
    case State::starting: return {"starting", selected};
    case State::unavailable: return {"unavailable", selected};
    case State::headphones: return {"headphones", "headphones"};
    case State::off: return {"off", selected};
    case State::ready: break;
  }
  PlaybackInfo info{"starting", selected};
  AcquireSRWLockShared(&session_lock);
  if (active && active->generation == reset_id.load()) {
    info.mode = ModeName(active->mode);
    const auto now = GetTickCount64();
    const auto recent = [now](ULONGLONG stamp, ULONGLONG age) {
      return stamp != 0 && (stamp >= now || now - stamp <= age);
    };
    if (!recent(active->last_mic.load(), 1000)) {
      info.state = recent(active->opened, 1000) ? "starting" : "unavailable";
    } else if (recent(active->match.load(), 420)) {
      info.state = recent(active->overlap.load(), 320) ? "doubleTalk" : "matched";
      info.delay_ms = active->delay.load();
      info.reduction_db = active->reduction.load();
    } else {
      info.state = recent(active->last_sound.load(), 1300) ? "learning" : "waiting";
    }
  }
  ReleaseSRWLockShared(&session_lock);
  return info;
}

const char* PlaybackSuppressionStatus() {
  const auto info = ReadPlaybackInfo();
  return state.load() == State::ready && std::strcmp(info.state, "unavailable") &&
      std::strcmp(info.state, "starting") ? "ready" : info.state;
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
  state.store(State::off);
}

bool ConfigurePlaybackSuppression(bool enabled, const std::string& endpoint,
                                  const std::string& mode) {
  if (enabled && mode != "auto" && mode != "headphones" &&
      mode != "speaker" && mode != "bluetooth") return false;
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
  if (enabled != worker.enabled || next != worker.endpoint || mode != worker.preference) {
    worker.enabled = enabled;
    worker.endpoint = std::move(next);
    worker.preference = mode;
    state.store(enabled ? State::starting : State::off);
    ResetPlaybackAnalysis();
    SetEvent(worker.wake);
  }
  ReleaseSRWLockExclusive(&request_lock);
  return true;
}
}  // namespace tuomeng
