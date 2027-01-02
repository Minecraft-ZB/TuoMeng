# Compile a local build-tree copy against the pinned flutter_webrtc 1.8.0.
# Keep the shared pub cache untouched and fail configuration on SDK drift.
if(NOT TARGET flutter_webrtc_plugin)
  message(FATAL_ERROR "Missing the flutter_webrtc Windows plugin")
endif()
get_target_property(webrtc_dir flutter_webrtc_plugin SOURCE_DIR)
get_target_property(webrtc_src flutter_webrtc_plugin SOURCES)
set(media_path "${webrtc_dir}/../common/cpp/src/flutter_media_stream.cc")
file(READ "${media_path}" media)
string(REPLACE "\r\n" "\n" media "${media}")
macro(replace_audio before after)
  string(FIND "${media}" "${before}" pos)
  if(pos EQUAL -1)
    message(FATAL_ERROR "flutter_webrtc audio adapter changed. Revalidate custom audio before upgrading.")
  endif()
  string(REPLACE "${before}" "${after}" media "${media}")
endmacro()
# A selected index isn't evidence of a switch. Check the actual ADM return.
foreach(device Playout Recording)
  replace_audio("base_->audio_device_->Set${device}Device(i);\n      found = true;"
      "found = base_->audio_device_->Set${device}Device(i) == 0;")
endforeach()
if(TUOMENG_USE_APM)
  replace_audio([=[#include "flutter_media_stream.h"]=]
      [=[#include "flutter_media_stream.h"
#define DREAMLINK_CAPTURE_PLUGIN
#include "capture_plugin.h"]=])
  replace_audio("base_->local_streams_[uuid] = stream;" [=[
  if (params.count(EncodableValue("captureFailed"))) {
    result->Error("CaptureFailed", "The selected microphone could not be opened");
    return;
  }
  base_->local_streams_[uuid] = stream;]=])
  # Never let the microphone constraints switch the render device. The
  # selected GUID goes straight to IMMDeviceEnumerator::GetDevice.
  string(FIND "${media}" "    char strRecordingName[256];" start)
  string(FIND "${media}" "    std::string uuid = base_->GenerateUUID();" end)
  if(start LESS 1 OR end LESS start)
    message(FATAL_ERROR "Unexpected GetUserAudio source layout")
  endif()
  string(SUBSTRING "${media}" 0 ${start} prefix)
  string(SUBSTRING "${media}" ${end} -1 suffix)
  set(custom [=[
    if (sourceId.empty()) sourceId = deviceId;
    if (sourceId.empty()) {
      char name[256]{}, guid[256]{};
      if (!base_->audio_device_->RecordingDeviceName(0, name, guid))
        sourceId = SanitizeDeviceIdFromAudioBuffers(name, guid);
    }
    auto requested = (audio_options.echo_cancellation ? 1 : 0) |
                     (audio_options.noise_suppression ? 2 : 0) |
                     (audio_options.auto_gain_control ? 4 : 0);
    audio_options.echo_cancellation = false;
    audio_options.auto_gain_control = false;
    audio_options.noise_suppression = false;
    audio_options.highpass_filter = false;
    scoped_refptr<RTCAudioSource> source = base_->factory_->CreateAudioSource(
        "audio_input", RTCAudioSource::SourceType::kCustom, audio_options);
]=])
  string(CONCAT media "${prefix}" "${custom}" "${suffix}")
  replace_audio([=[    std::string track_id = track->id().std_string();]=] [=[
    std::string track_id = track->id().std_string();
    const int applied = dreamOpen ? dreamOpen(track_id.c_str(), sourceId.c_str(),
        requested, source.get(), track.get()) : -1;
    if (applied < 0 || requested != applied) {
      if (dreamClose) dreamClose(track_id.c_str());
      params[EncodableValue("captureFailed")] = EncodableValue(true);
      return;
    }
    audio_options.echo_cancellation = (applied & 1) != 0;
    audio_options.noise_suppression = (applied & 2) != 0;
    audio_options.auto_gain_control = (applied & 4) != 0;]=])
  replace_audio([=[  for (auto track : audio_tracks.std_vector()) {
    stream->RemoveTrack(track);]=]
    [=[  for (auto track : audio_tracks.std_vector()) {
    if (dreamClose) dreamClose(track->id().std_string().c_str());
    stream->RemoveTrack(track);]=])
  replace_audio([=[  for (auto it : base_->local_streams_) {]=]
      [=[  if (dreamClose) dreamClose(track_id.c_str());
  for (auto it : base_->local_streams_) {]=])
  replace_audio("found = base_->audio_device_->SetPlayoutDevice(i) == 0;"
      "found = base_->audio_device_->SetPlayoutDevice(i) == 0;\n      if (found && dreamRender) dreamRender(device_id.c_str());")
  target_include_directories(flutter_webrtc_plugin PRIVATE "${CMAKE_CURRENT_LIST_DIR}")
endif()
set(copy "${CMAKE_CURRENT_BINARY_DIR}/dreamlink_media_stream.cc")
file(WRITE "${copy}.in" "${media}")
configure_file("${copy}.in" "${copy}" COPYONLY)
list(FILTER webrtc_src EXCLUDE REGEX "flutter_media_stream\\.cc$")
list(APPEND webrtc_src "${copy}")
# Verify the selected source before opening loopback. Never let a stale HWND
# broaden window-only audio into capture of every other application.
file(READ "${webrtc_dir}/../common/cpp/src/flutter_screen_capture.cc" media)
string(REPLACE "\r\n" "\n" media "${media}")
replace_audio("  if (capture_audio) {" [=[
  const auto selected = FindSource(source_id);
  if (!selected.get()) {
    result->Error("Bad Arguments", "Desktop source unavailable");
    return;
  }
  // Windows can deny a background process permission to steal focus.
  // A failed Start must never look like a live, watchable screen. Start
  // before opening loopback or registering any tracks with Flutter.
  RTCDesktopCapturerOptions options;
  options.show_cursor = show_cursor;
  options.focus_window = false;
  options.allow_wgc_window_capturer = selected->type() == kWindow;
  options.wgc_border_required = true;
  auto desktop_capturer =
      base_->desktop_device_->CreateDesktopCapturerWithOptions(selected, options);
  if (!desktop_capturer.get() ||
      desktop_capturer->Start(uint32_t(fps)) != RTCDesktopCapturer::CS_RUNNING) {
    result->Error("CaptureFailed", "Desktop capture could not start");
    return;
  }
  if (capture_audio) {]=])
replace_audio([=[  scoped_refptr<RTCDesktopCapturer> desktop_capturer =
      base_->desktop_device_->CreateDesktopCapturer(source, show_cursor);]=]
    [=[  // Started and checked above.]=])
replace_audio("  desktop_capturer->Start(uint32_t(fps));" "  // Capture already running.")
replace_audio("CreateLoopbackCapturer(source_id);" [=[CreateLoopbackCapturer(
        selected->type() == kWindow ? source_id : std::string("display"));]=])
set(screen_copy "${CMAKE_CURRENT_BINARY_DIR}/dreamlink_screen_capture.cc")
file(WRITE "${screen_copy}.in" "${media}")
configure_file("${screen_copy}.in" "${screen_copy}" COPYONLY)
list(FILTER webrtc_src EXCLUDE REGEX "(flutter_screen_capture|loopback_capturer_factory)\\.cc$")
list(APPEND webrtc_src "${screen_copy}" "${CMAKE_CURRENT_LIST_DIR}/share_loopback.cc")
target_include_directories(flutter_webrtc_plugin PRIVATE "${CMAKE_CURRENT_LIST_DIR}")
set_property(TARGET flutter_webrtc_plugin PROPERTY SOURCES "${webrtc_src}")
