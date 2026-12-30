#include "echo_test.h"

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <process.h>
#include <sapi.h>
#include <wrl/client.h>

#include <atomic>
#include <cstring>
#include <memory>

#include "echo_test_audio.h"
#include "playback_suppression.h"

namespace tuomeng::selftest {
namespace {
using Microsoft::WRL::ComPtr;
enum class Phase { idle, preparing, recording, processing, ready, raw,
                   filtered, device, speech, headphones, expired };
enum class Replay { none, raw, filtered };
std::atomic<Phase> phase{Phase::idle};
std::atomic<Replay> replay{Replay::none};
std::atomic<bool> cancelled{false}, bluetooth{false}, quiet{false}, clipped{false};
std::atomic<int> elapsed{0}, reduction{-1};
HANDLE worker = nullptr;  // Only the owning Flutter platform thread touches this.

struct Request {
  std::wstring input;
  std::wstring output;
  std::string mode;
};

// No filesystem, temporary recording URL, channel payload, or LiveKit track.
// Ownership stays with this one worker for the entire test.
struct Recording {
  Clip dry = Clip(kFrames);
  Clip wet = Clip(kFrames);
  ~Recording() {
    SecureZeroMemory(dry.data(), dry.size() * sizeof(int16_t));
    SecureZeroMemory(wet.data(), wet.size() * sizeof(int16_t));
  }
};

bool SelectChinese(ISpVoice* voice) {
  ComPtr<ISpObjectTokenCategory> category;
  ComPtr<IEnumSpObjectTokens> list;
  ComPtr<ISpObjectToken> token;
  return SUCCEEDED(CoCreateInstance(CLSID_SpObjectTokenCategory, nullptr,
      CLSCTX_INPROC_SERVER, IID_PPV_ARGS(category.GetAddressOf()))) &&
      SUCCEEDED(category->SetId(SPCAT_VOICES, FALSE)) &&
      SUCCEEDED(category->EnumTokens(L"Language=804", nullptr, list.GetAddressOf())) &&
      list->Next(1, token.GetAddressOf(), nullptr) == S_OK &&
      SUCCEEDED(voice->SetVoice(token.Get()));
}

// Render only predefined instructions using an installed offline Windows
// voice, before acquiring the microphone. The synthesizer never sees input.
bool Phrase(Clip& prompt, int start, const wchar_t* cn, const wchar_t* other) {
  ComPtr<ISpVoice> voice;
  ComPtr<IStream> memory;
  ComPtr<ISpStream> stream;
  WAVEFORMATEX fmt{WAVE_FORMAT_PCM, 1, 24000, 48000, 2, 16, 0};
  if (FAILED(CoCreateInstance(CLSID_SpVoice, nullptr, CLSCTX_INPROC_SERVER,
                             IID_PPV_ARGS(voice.GetAddressOf()))) ||
      FAILED(CreateStreamOnHGlobal(nullptr, TRUE, memory.GetAddressOf())) ||
      FAILED(CoCreateInstance(CLSID_SpStream, nullptr, CLSCTX_INPROC_SERVER,
                             IID_PPV_ARGS(stream.GetAddressOf()))) ||
      FAILED(stream->SetBaseStream(memory.Get(), SPDFID_WaveFormatEx, &fmt)) ||
      FAILED(voice->SetOutput(stream.Get(), FALSE))) return false;
  const auto text = SelectChinese(voice.Get()) ? cn : other;
  if (FAILED(voice->SetRate(0)) ||
      FAILED(voice->Speak(text, SPF_IS_NOT_XML, nullptr))) return false;
  voice.Reset();
  stream.Reset();
  Clip samples(24000 * 4);
  ULONG bytes = 0;
  if (FAILED(memory->Seek(LARGE_INTEGER{}, STREAM_SEEK_SET, nullptr)) ||
      FAILED(memory->Read(samples.data(), static_cast<ULONG>(samples.size() * 2),
                          &bytes)) || bytes < 12000) return false;
  const int length = static_cast<int>(bytes / 2);
  int peak = 0;
  for (int i = 0; i < length; ++i) {
    peak = std::max(peak, std::abs(static_cast<int>(samples[i])));
  }
  if (peak < 100) return false;
  for (int i = 0; i < length; ++i) {
    const double scale = std::min(1.0, (length - i) / 300.0) * 16500.0 / peak;
    const int next = std::min(i + 1, length - 1);
    prompt[start + 2 * i] = static_cast<int16_t>(samples[i] * scale);
    prompt[start + 2 * i + 1] =
        static_cast<int16_t>((samples[i] + samples[next]) * 0.5 * scale);
  }
  return true;
}

struct Audio {
  ComPtr<IAudioClient> client;
  bool running = false;
  bool Open(IMMDevice* endpoint) {
    WAVEFORMATEX fmt{WAVE_FORMAT_PCM, 1, kRate, kRate * 2, 2, 16, 0};
    const DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                        AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    return SUCCEEDED(endpoint->Activate(__uuidof(IAudioClient),
        CLSCTX_INPROC_SERVER, nullptr,
        reinterpret_cast<void**>(client.GetAddressOf()))) &&
        SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 800000,
                                     0, &fmt, nullptr));
  }
  bool Begin() {
    running = !cancelled.load() && SUCCEEDED(client->Start());
    return running;
  }
  ~Audio() {
    if (running) client->Stop();
  }
};

// Pin both endpoint IDs for this run. Never switch to a different microphone
// when a device disappears. A replay opens only the output device.
bool Transfer(IMMDevice* output, const Clip& source, IMMDevice* input = nullptr,
              Clip* capture = nullptr) {
  Audio sink, mic;
  ComPtr<IAudioRenderClient> render;
  ComPtr<IAudioCaptureClient> reader;
  UINT32 capacity = 0;
  if (cancelled.load() || !sink.Open(output) ||
      FAILED(sink.client->GetBufferSize(&capacity)) || !capacity ||
      FAILED(sink.client->GetService(IID_PPV_ARGS(render.GetAddressOf())))) return false;
  if (input && (!capture || cancelled.load() || !mic.Open(input) ||
      FAILED(mic.client->GetService(IID_PPV_ARGS(reader.GetAddressOf()))))) return false;
  const auto deadline = GetTickCount64() + 11500;
  UINT32 sent = 0, recorded = 0;
  while (!cancelled.load() && GetTickCount64() < deadline) {
    UINT32 padding = 0;
    if (FAILED(sink.client->GetCurrentPadding(&padding)) || padding > capacity) return false;
    const UINT32 count = std::min(capacity - padding, kFrames - sent);
    if (count) {
      BYTE* data = nullptr;
      if (FAILED(render->GetBuffer(count, &data))) return false;
      std::memcpy(data, source.data() + sent, count * sizeof(int16_t));
      if (FAILED(render->ReleaseBuffer(count, 0))) return false;
      sent += count;
    }
    if (!sink.running) {
      if (reader && !mic.Begin()) return false;
      if (!sink.Begin()) return false;
      if (reader) phase.store(Phase::recording);
    }
    if (reader) {
      UINT32 packet = 0;
      if (FAILED(reader->GetNextPacketSize(&packet))) return false;
      while (packet && !cancelled.load()) {
        BYTE* data = nullptr;
        DWORD flags = 0;
        if (FAILED(reader->GetBuffer(&data, &packet, &flags, nullptr, nullptr)) ||
            !packet) return false;
        const UINT32 take = std::min(packet, kFrames - recorded);
        if (data && !(flags & AUDCLNT_BUFFERFLAGS_SILENT)) {
          std::memcpy(capture->data() + recorded, data, take * sizeof(int16_t));
        }
        if (FAILED(reader->ReleaseBuffer(packet))) return false;
        recorded += take;
        elapsed.store(static_cast<int>(recorded / 48));
        if (recorded == kFrames) return sent >= 9 * kRate;
        if (FAILED(reader->GetNextPacketSize(&packet))) return false;
      }
    } else {
      elapsed.store(static_cast<int>((sent - padding - count) / 48));
      if (!padding && !count && sent == kFrames) return true;
    }
    Sleep(4);
  }
  return false;
}

Phase Session(const Request& request) {
  ComPtr<IMMDeviceEnumerator> devices;
  ComPtr<IMMDevice> input, output;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
      CLSCTX_INPROC_SERVER, IID_PPV_ARGS(devices.GetAddressOf()))) ||
      FAILED(devices->GetDevice(request.input.c_str(), input.GetAddressOf())) ||
      FAILED(devices->GetDevice(request.output.c_str(), output.GetAddressOf()))) {
    return Phase::device;
  }
  const auto mode = SelectMode(request.mode, output.Get(), request.output);
  if (mode == EchoMode::headphones) return Phase::headphones;
  bluetooth.store(mode == EchoMode::bluetooth);
  Clip prompt(kFrames);
  if (cancelled.load() || !Phrase(prompt, 16800,
      L"\u4f60\u597d\uff0c\u8fd9\u91cc\u662f\u6258\u68a6\u3002\u8bf7\u5148\u5b89\u9759\u542c\u6211\u8bf4\u8bdd\u3002",
      L"Hello. Please just listen to my voice for a moment.") ||
      cancelled.load() || !Phrase(prompt, kRate * 5,
      L"\u73b0\u5728\u4e00\u8d77\u8bf4\u8bdd\u3002\u4e00\uff0c\u4e8c\uff0c\u4e09\uff0c\u56db\uff0c\u4e94\u3002",
      L"Now speak with me. One, two, three, four, five.")) return Phase::speech;
  Recording recording;
  if (!Transfer(output.Get(), prompt, input.Get(), &recording.dry)) return Phase::device;
  input.Reset();
  if (cancelled.load()) return Phase::idle;
  phase.store(Phase::processing);
  {
    auto pipeline = std::make_unique<PlaybackPipeline>(mode);
    const auto measured = Compare(prompt, recording.dry, recording.wet, *pipeline);
    quiet.store(measured.quiet);
    clipped.store(measured.clipped);
    reduction.store(measured.reduction);
    SecureZeroMemory(pipeline.get(), sizeof(PlaybackPipeline));
  }
  phase.store(Phase::ready);
  const auto deadline = GetTickCount64() + 180000;
  while (!cancelled.load() && GetTickCount64() < deadline) {
    const auto next = replay.exchange(Replay::none);
    if (next == Replay::none) {
      Sleep(15);
      continue;
    }
    const bool wet = next == Replay::filtered;
    elapsed.store(0);
    phase.store(wet ? Phase::filtered : Phase::raw);
    if (!Transfer(output.Get(), wet ? recording.wet : recording.dry)) {
      return Phase::device;
    }
    phase.store(Phase::ready);
  }
  return Phase::expired;
}

unsigned __stdcall Run(void* parameter) {
  std::unique_ptr<Request> request(static_cast<Request*>(parameter));
  Phase final_phase = Phase::device;
  if (SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
    final_phase = Session(*request);
    CoUninitialize();
  }
  phase.store(cancelled.load() ? Phase::idle : final_phase);
  return 0;
}

std::wstring Decode(const std::string& value) {
  if (value.empty() || value.size() > 2048) return {};
  std::wstring out(value.size(), L'\0');
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      value.data(), static_cast<int>(value.size()), out.data(),
      static_cast<int>(out.size()));
  if (size <= 0) return {};
  out.resize(static_cast<size_t>(size));
  return out;
}
}  // namespace

#ifdef TM_TEST_VOICE
// Exercise the synthesis and memory stream on a Windows build worker.
// No endpoint, recording or playback is opened by this check.
bool TestPrompt() {
  if (FAILED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) return false;
  Clip prompt(kFrames);
  const bool ok = Phrase(prompt, 16800, L"\u4f60\u597d\uff0c\u8fd9\u91cc\u662f\u6258\u68a6",
                         L"Hello. Please listen to my voice.");
  CoUninitialize();
  return ok;
}
#endif

bool Start(const std::string& input, const std::string& output,
           const std::string& mode) {
  if (worker) {
    if (WaitForSingleObject(worker, 0) != WAIT_OBJECT_0) return false;
    CloseHandle(worker);
    worker = nullptr;
  }
  auto request = std::make_unique<Request>(Request{Decode(input), Decode(output), mode});
  if (request->input.empty() || request->output.empty() ||
      (mode != "auto" && mode != "speaker" && mode != "bluetooth")) return false;
  cancelled.store(false);
  replay.store(Replay::none);
  elapsed.store(0);
  reduction.store(-1);
  quiet.store(false);
  clipped.store(false);
  bluetooth.store(false);
  phase.store(Phase::preparing);
  auto* raw = request.release();
  worker = reinterpret_cast<HANDLE>(_beginthreadex(nullptr, 0, Run, raw, 0, nullptr));
  if (!worker) {
    delete raw;
    phase.store(Phase::device);
  }
  return worker != nullptr;
}

bool Play(bool filtered) {
  Replay empty = Replay::none;
  return phase.load() == Phase::ready && !cancelled.load() &&
      replay.compare_exchange_strong(empty, filtered ? Replay::filtered : Replay::raw);
}

bool Stop(bool shutdown) {
  cancelled.store(true);
  if (worker && WaitForSingleObject(worker, shutdown ? INFINITE : 0) == WAIT_OBJECT_0) {
    CloseHandle(worker);
    worker = nullptr;
    phase.store(Phase::idle);
  }
  return !worker;
}

Info Read() {
  const char* names[] = {"idle", "preparing", "recording", "processing",
                         "ready", "raw", "filtered", "device", "speech",
                         "headphones", "expired"};
  const auto current = phase.load();
  return {names[static_cast<int>(current)], elapsed.load(), reduction.load(),
          quiet.load(), clipped.load(), bluetooth.load()};
}
}  // namespace tuomeng::selftest
