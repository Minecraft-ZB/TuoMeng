#include "microphone_gain.h"

#include <windows.h>
#include <process.h>
#include <wrl/client.h>
#include <atomic>
#include <map>
#include <memory>
#include <string>

#include "capture_frame.h"
#include "echo_trace.h"
#include "capture_plugin.h"
#include "microphone_activity.h"
#include "wasapi_audio.h"
#include "windows_cue.h"

#ifdef _MSC_VER
#pragma warning(push, 0)
#endif
#include <rtc_audio_source.h>
#include <rtc_audio_track.h>
#ifdef _MSC_VER
#pragma warning(pop)
#endif

namespace {
using Microsoft::WRL::ComPtr;
using namespace tuomeng;

MicrophoneActivity activity;
std::atomic<int> gain_percent{100};
std::atomic<uint32_t> frames_seen{0}, voiced{0};
std::atomic<int64_t> next_session{0};
SRWLOCK report_lock = SRWLOCK_INIT;
CaptureReport published;

// The custom source bypasses the sender's default audio transport, so there
// is no WebRTC AGC or denoiser ahead of the APM. Only final mono PCM is sent.
struct Capture {
  libwebrtc::scoped_refptr<libwebrtc::RTCAudioSource> source;
  libwebrtc::scoped_refptr<libwebrtc::RTCAudioTrack> track;
  std::wstring endpoint;
  int flags;
  std::atomic<int> applied{-1};
  AudioEvent ready;
  HANDLE stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  HANDLE worker = nullptr;
  std::array<int16_t, 480> mono{};
  size_t used = 0;
  bool packet_muted = false;
  bool interrupted = false;
  int flush_blocks = 0;
  CaptureMeter meter;

  // Do not make the audio callback wait for a Dart diagnostics request.
  // Updates carry counters, so a busy lock only skips one meter refresh.
  void Publish() {
    if (!TryAcquireSRWLockExclusive(&report_lock)) return;
    if (!published.active || meter.report.session >= published.session)
      published = meter.report;
    ReleaseSRWLockExclusive(&report_lock);
  }

  Capture(const char* device, int options, void* audio, void* owner)
      : source(static_cast<libwebrtc::RTCAudioSource*>(audio)),
        track(static_cast<libwebrtc::RTCAudioTrack*>(owner)),
        endpoint(EndpointId(device)), flags(options) {
    meter.report.session = ++next_session;
    meter.report.flags = flags;
  }
  ~Capture() {
    if (worker) {
      SetEvent(stop);
      WaitForSingleObject(worker, INFINITE);
      CloseHandle(worker);
    }
    if (stop) CloseHandle(stop);
    echo_trace.Discard(meter.report.session);
    SecureZeroMemory(mono.data(), sizeof(mono));
    AcquireSRWLockExclusive(&report_lock);
    if (published.session == meter.report.session) published = {};
    ReleaseSRWLockExclusive(&report_lock);
  }

  bool Starting() const { return WaitForSingleObject(stop, 0) == WAIT_TIMEOUT; }

  bool Send(CaptureFrame& frame, int64_t tick) {
    if (!Starting()) return false;
    const bool reported_gap = interrupted;
    interrupted = false;
    meter.report.gain_percent = gain_percent.load();
    meter.report.enhanced_noise = AcousticProcessor::EnhancedNoise();
    meter.report.legacy_echo = AcousticProcessor::LegacyEcho();
    if (packet_muted || !track->enabled()) {
      // A 10 ms frame may span a packet recorded while push-to-talk was off.
      // Never deliver a partial muted frame. Flush the DSP's lookahead with
      // zeroes and discard its tail before enabling the sender again.
      packet_muted = false;
      mono.fill(0);
      if (flush_blocks > 0) {
        if (!frame.Process(tick, mono.data(), gain_percent.load())) return false;
        --flush_blocks;
      }
      echo_trace.Discard(meter.report.session);
      frame.pipeline.Muted();
      meter.Muted(GetTickCount64());
      Publish();
      if (Starting()) source->CaptureFrame(mono.data(), 16, 48000, 1, 480);
      return true;
    }
    if (flush_blocks > 0 && flush_blocks < 4) {
      // Fast taps shorter than the processing delay can otherwise replay the
      // previous syllable when the user unmutes.
      std::array<int16_t, 480> silence{};
      while (flush_blocks > 0) {
        if (!frame.Process(tick - flush_blocks * 480, silence.data(),
                           gain_percent.load())) return false;
        --flush_blocks;
      }
    }
    if (!frame.Process(tick, mono.data(), meter.report.gain_percent)) return false;
    flush_blocks = 4;
    if (!reported_gap && frame.pipeline.repair == CaptureRepair::clock)
      ++meter.report.discontinuities;
    meter.Recovered(frame.pipeline.repair);
    if (!Starting()) return false;
    // A mute may arrive during a recovery. Never count a discarded block
    // as transmitted speech, and drain pending lookahead on the next tap.
    if (!track->enabled()) {
      packet_muted = true;
      echo_trace.Discard(meter.report.session);
      frame.pipeline.Muted();
      meter.Muted(GetTickCount64());
      Publish();
      return true;
    }
    std::array<float, 480> level{};
    if (!frame.far_only)
      std::copy(frame.output.begin(), frame.output.end(), level.begin());
    const bool speaking = activity.Measure(480, 480, level.data());
    if (speaking)
      voiced.fetch_add(1u, std::memory_order_relaxed);
    frames_seen.fetch_add(1u, std::memory_order_relaxed);
    meter.Observe(frame.pipeline.power, GetTickCount64(), speaking,
                  frame.pipeline.recognized, frame.pipeline.delay.load());
    Publish();
    if (Starting() && track->enabled()) {
      source->CaptureFrame(frame.output.data(), 16, 48000, 1, 480);
      if (echo_trace.active() && track->enabled()) {
        const auto& p = frame.pipeline;
        echo_trace.Push(GetTickCount64(), meter.report.session, p.reference_id,
                        p.trace_reference.data(), mono.data(), frame.output.data(),
                        p.coverage.samples, p.coverage.adjusted, p.delay.load(),
                        p.margin(), meter.report.gain_percent,
                        p.repair != CaptureRepair::none);
      }
    }
    return true;
  }

  void Record() {
    ComPtr<IMMDeviceEnumerator> devices;
    ComPtr<IMMDevice> device;
    ComPtr<IAudioCaptureClient> reader;
    SharedAudio mic;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(devices.GetAddressOf()))) ||
        FAILED(devices->GetDevice(endpoint.c_str(), device.GetAddressOf())) ||
        !mic.Open(device.Get()) ||
        FAILED(mic.client->GetService(IID_PPV_ARGS(reader.GetAddressOf())))) return;
    auto frame = std::make_unique<CaptureFrame>(flags);
    if (frame->pipeline.processor.Applied() != flags || !Starting() ||
        !mic.Begin()) return;
    if (applied.exchange(frame->pipeline.processor.Applied()) >= 0)
      meter.Recovered(CaptureRepair::reopened);
    meter.report.active = 1;
    meter.report.muted = !track->enabled();
    Publish();
    SetEvent(ready.handle);
    const HANDLE handles[] = {stop, mic.event.handle};
    LARGE_INTEGER frequency{};
    QueryPerformanceFrequency(&frequency);
    used = 0;
    packet_muted = false;
    interrupted = false;
    flush_blocks = 0;
    while (Starting()) {
      const auto signal = WaitForMultipleObjects(2, handles, FALSE, 1500);
      if (signal != WAIT_OBJECT_0 + 1) break;
      while (Starting()) {
        BYTE* data = nullptr;
        UINT32 size = 0;
        DWORD status = 0;
        UINT64 timestamp = 0;
        const auto hr = reader->GetBuffer(&data, &size, &status, nullptr, &timestamp);
        if (hr == AUDCLNT_S_BUFFER_EMPTY) break;
        if (FAILED(hr)) return;
        if (status & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
          if (meter.report.last_frame) {
            ++meter.report.discontinuities;
            interrupted = true;
          }
          used = 0;
        }
        int64_t tick = static_cast<int64_t>(static_cast<double>(timestamp) * .0048);
        LARGE_INTEGER now{};
        QueryPerformanceCounter(&now);
        const auto local_tick = static_cast<int64_t>(
            static_cast<double>(now.QuadPart) * 48000. /
            static_cast<double>(frequency.QuadPart)) - size;
        if (!timestamp || (status & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR) ||
            std::abs(tick - local_tick) > 12000)
          tick = local_tick;
        const auto* input = reinterpret_cast<const int16_t*>(data);
        const bool muted = !track->enabled();
        bool ok = true;
        for (UINT32 j = 0; j < size && ok; ++j) {
          packet_muted |= muted;
          mono[used++] = muted || !data ||
              (status & AUDCLNT_BUFFERFLAGS_SILENT) ? 0 : input[j];
          if (used == mono.size()) {
            used = 0;
            ok = Send(*frame, tick + j + 1);
          }
        }
        if (FAILED(reader->ReleaseBuffer(size)) || !ok) return;
      }
    }
  }

  static unsigned __stdcall Run(void* parameter) {
    auto& capture = *static_cast<Capture*>(parameter);
    if (SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
      // Recover only this same endpoint. Never choose another microphone
      // behind the user's back when a manually selected device disappears.
      DWORD backoff = 350;
      for (;;) {
        const auto previous = capture.meter.report.last_frame;
        capture.Record();
        capture.meter.report.active = 0;
        capture.Publish();
        SetEvent(capture.ready.handle);
        if (capture.meter.report.last_frame != previous) backoff = 350;
        if (capture.applied.load() < 0 ||
            WaitForSingleObject(capture.stop, backoff) != WAIT_TIMEOUT) break;
        backoff = std::min<DWORD>(3500, backoff * 2);
        // The user may have muted the failed device in the meantime.
        // Re-opening it must wait until the owner explicitly enables it.
        while (!capture.track->enabled()) {
          if (WaitForSingleObject(capture.stop, 100) != WAIT_TIMEOUT) break;
        }
        if (!capture.Starting()) break;
      }
      CoUninitialize();
    }
    SetEvent(capture.ready.handle);
    return 0;
  }
};

// Stream and track disposal are both reported. Both closes are idempotent.
std::map<std::string, std::unique_ptr<Capture>> sessions;
int Open(const char* key, const char* device, int flags, void* source, void* track) {
  if (!key || !source || !track || !device || sessions.count(key)) return -1;
  auto capture = std::make_unique<Capture>(device, flags, source, track);
  if (capture->endpoint.empty() || !capture->stop || !capture->ready.handle)
    return -1;
  capture->worker = reinterpret_cast<HANDLE>(
      _beginthreadex(nullptr, 0, Capture::Run, capture.get(), 0, nullptr));
  if (!capture->worker ||
      WaitForSingleObject(capture->ready.handle, 2500) != WAIT_OBJECT_0 ||
      capture->applied.load() != flags) return -1;
  const int result = capture->applied.load();
  sessions.emplace(key, std::move(capture));
  return result;
}

void Close(const char* key) { if (key) sessions.erase(key); }
}  // namespace

tuomeng::CaptureReport tuomeng::ReadCaptureDiagnostics() {
  AcquireSRWLockShared(&report_lock);
  auto result = published;
  ReleaseSRWLockShared(&report_lock);
  result.MeasureAge(GetTickCount64());
  return result;
}

bool AttachMicrophoneProcessing() {
  DreamLinkBindAudio(Open, Close, tuomeng::SelectCueOutput);
  return true;
}

bool SetMicrophoneGain(int percent) {
  if (!tuomeng::MicrophoneGainFilter::Valid(percent)) return false;
  gain_percent.store(percent);
  return true;
}

bool EnableMicrophoneActivity(bool enabled) {
  activity.Enable(enabled);
  return true;
}

int64_t MicrophoneCapturePulse() {
  return (static_cast<int64_t>(voiced.load() & 0x7fffffffu) << 32) |
         frames_seen.load();
}
int TakeMicrophoneActivity() { return activity.Take(); }

void ShutdownMicrophoneGain() {
  DreamLinkBindAudio(nullptr, nullptr, nullptr);
  sessions.clear();
  activity.Enable(false);
  tuomeng::StopPlaybackSuppression();
  gain_percent.store(100);
}
