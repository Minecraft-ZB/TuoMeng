# Locked to the release and Abseil revision in the upstream Meson wrap.
# No prebuilt APM DLL or machine-wide Python/Meson dependency.
include(FetchContent)
enable_language(C)
if(POLICY CMP0135)
  cmake_policy(SET CMP0135 NEW)
endif()
set(ABSL_ENABLE_INSTALL OFF CACHE BOOL "" FORCE)
set(ABSL_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(ABSL_PROPAGATE_CXX_STD ON CACHE BOOL "" FORCE)
set(CMAKE_CXX_STANDARD 17)
FetchContent_Declare(dreamlink_absl
  URL https://github.com/abseil/abseil-cpp/releases/download/20240722.0/abseil-cpp-20240722.0.tar.gz
  URL_HASH SHA256=f50e5ac311a81382da7fa75b97310e4b9006474f9560ac46f54a9967f07d4ae3)
FetchContent_Declare(dreamlink_apm
  URL https://freedesktop.org/software/pulseaudio/webrtc-audio-processing/webrtc-audio-processing-2.1.tar.gz
  URL_HASH SHA256=35e86b986d02ea15f3d04741a1a5a735ba399bc0fac0ee089c39480e35fc3253)
FetchContent_MakeAvailable(dreamlink_absl dreamlink_apm)
set(apm_root "${dreamlink_apm_SOURCE_DIR}/webrtc")

# Only the x64 translation units of this exact upstream release. Keep AVX2
# local to its runtime-dispatched kernels so ordinary x64 CPUs stay supported.
set(apm_src "")
foreach(dir api common_audio rtc_base system_wrappers modules/audio_coding
            modules/audio_processing modules/third_party/fft
            third_party/pffft third_party/rnnoise)
  file(READ "${apm_root}/${dir}/meson.build" manifest)
  string(REGEX MATCHALL "'[a-zA-Z0-9_/.-]+\\.cc?'" entries "${manifest}")
  foreach(entry IN LISTS entries)
    string(REPLACE "'" "" name "${entry}")
    if(name MATCHES "_mips\\.|_neon\\.|warn_current_thread_is_deadlocked")
      continue()
    endif()
    set(src "${apm_root}/${dir}/${name}")
    # These two AGC2 sources use C++20 designated initializers. Keep the
    # other APM and Abseil translation units on the runner's C++17 ABI.
    if(MSVC AND name MATCHES "(^|/)(input_volume_stats_reporter|gain_controller2)\\.cc$")
      set_property(SOURCE "${src}" APPEND PROPERTY COMPILE_OPTIONS "/std:c++20")
    endif()
    if(name MATCHES "_avx2\\.cc$")
      if(MSVC)
        set_source_files_properties("${src}" PROPERTIES COMPILE_OPTIONS "/arch:AVX2")
      else()
        set_source_files_properties("${src}" PROPERTIES COMPILE_OPTIONS "-mavx2;-mfma")
      endif()
    endif()
    list(APPEND apm_src "${src}")
  endforeach()
endforeach()
add_library(tuomeng_apm STATIC ${apm_src}
  "${CMAKE_CURRENT_LIST_DIR}/acoustic_processor.cpp")
target_include_directories(tuomeng_apm PRIVATE "${apm_root}")
target_compile_definitions(tuomeng_apm PRIVATE WEBRTC_LIBRARY_IMPL
  WEBRTC_ENABLE_AVX2 WEBRTC_APM_DEBUG_DUMP=0 NDEBUG)
target_link_libraries(tuomeng_apm PRIVATE absl::base absl::flags absl::strings
  absl::numeric absl::synchronization absl::bad_optional_access)
if(WIN32)
  target_compile_definitions(tuomeng_apm PRIVATE WEBRTC_WIN NOMINMAX
    _WINSOCKAPI_ _USE_MATH_DEFINES __STDC_FORMAT_MACROS=1)
  target_link_libraries(tuomeng_apm PRIVATE winmm ws2_32)
  if(MSVC)
    target_compile_options(tuomeng_apm PRIVATE /bigobj /MP /utf-8)
  endif()
else()
  target_compile_definitions(tuomeng_apm PRIVATE WEBRTC_POSIX WEBRTC_LINUX
    WEBRTC_THREAD_RR _GNU_SOURCE)
endif()
# Distribute the notices alongside the executable.
set(apm_notices "${CMAKE_CURRENT_BINARY_DIR}/audio-licenses.txt")
file(WRITE "${apm_notices}" "WebRTC audio processing 2.1 and its dependencies\n")
foreach(license LICENSE PATENTS common_audio/third_party/ooura/LICENSE
    common_audio/third_party/spl_sqrt_floor/LICENSE modules/third_party/fft/LICENSE
    third_party/pffft/LICENSE third_party/rnnoise/COPYING)
  if(EXISTS "${apm_root}/${license}")
    file(READ "${apm_root}/${license}" notice)
    file(APPEND "${apm_notices}" "\n${license}\n${notice}\n")
  endif()
endforeach()
file(READ "${dreamlink_absl_SOURCE_DIR}/LICENSE" notice)
file(APPEND "${apm_notices}" "\nAbseil 20240722.0\n${notice}\n")
