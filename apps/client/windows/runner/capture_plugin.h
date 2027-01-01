#pragma once

// The only bridge between the Flutter plugin DLL and the runner. The DLL
// owns the LiveKit objects. The runner owns WASAPI capture and the APM.
using CaptureOpen = int (*)(const char*, const char*, int, void*, void*);
using CaptureClose = void (*)(const char*);
using RenderSelected = void (*)(const char*);

#ifdef DREAMLINK_CAPTURE_PLUGIN
namespace {
CaptureOpen dreamOpen = nullptr;
CaptureClose dreamClose = nullptr;
RenderSelected dreamRender = nullptr;
}
extern "C" __declspec(dllexport) void DreamLinkBindAudio(
    CaptureOpen open, CaptureClose close, RenderSelected output) {
  dreamOpen = open;
  dreamClose = close;
  dreamRender = output;
}
#else
extern "C" __declspec(dllimport) void DreamLinkBindAudio(
    CaptureOpen, CaptureClose, RenderSelected);
#endif
