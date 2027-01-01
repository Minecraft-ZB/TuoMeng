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
FetchContent_Declare(dreamlink_rnnoise
  URL https://codeload.github.com/xiph/rnnoise/tar.gz/refs/tags/v0.1.1
  URL_HASH SHA256=1641712c9ae31f3b364e8b2f2e0ec3ce24330e76055c151f695941b0ea5d3987)
FetchContent_MakeAvailable(dreamlink_absl dreamlink_apm dreamlink_rnnoise)
set(apm_root "${dreamlink_apm_SOURCE_DIR}/webrtc")

# Xiph's complete 48 kHz denoiser, distinct from WebRTC's VAD-only weights.
# The original embedded model ships statically. No per-user model downloads.
set(noise_dir "${dreamlink_rnnoise_SOURCE_DIR}")
# MSVC has no C99 variable-length arrays. Preserve the five exact stack
# lengths used by the fixed-frame model, in generated build copies only.
set(noise_pitch "${noise_dir}/src/pitch.c")
set(noise_lpc "${noise_dir}/src/celt_lpc.c")
if(MSVC)
  function(noise_msvc_stack unit)
    file(READ "${${unit}}" source)
    foreach(decl IN LISTS ARGN)
      string(REPLACE ":" ";" fields "${decl}")
      list(GET fields 0 kind)
      list(GET fields 1 name)
      list(GET fields 2 length)
      set(old "${kind} ${name}[${length}];")
      string(FIND "${source}" "${old}" found)
      if(found LESS 0)
        message(FATAL_ERROR "RNNoise stack adapter needs review: ${name}")
      endif()
      string(REPLACE "${old}"
        "${kind} *${name} = (${kind} *)_alloca(sizeof(${kind}) * (${length}));"
        source "${source}")
    endforeach()
    set(generated "${CMAKE_CURRENT_BINARY_DIR}/${unit}.c")
    file(WRITE "${generated}" "#include <malloc.h>\n${source}")
    set(${unit} "${generated}" PARENT_SCOPE)
  endfunction()
  noise_msvc_stack(noise_pitch "opus_val16:x_lp4:len>>2" "opus_val16:y_lp4:lag>>2"
    "opus_val32:xcorr:max_pitch>>1" "opus_val32:yy_lookup:maxperiod+1")
  noise_msvc_stack(noise_lpc "opus_val16:xx:n")
endif()
add_library(tuomeng_rnnoise STATIC
  "${noise_dir}/src/denoise.c" "${noise_dir}/src/rnn.c"
  "${noise_dir}/src/rnn_data.c" "${noise_dir}/src/rnn_reader.c"
  "${noise_pitch}" "${noise_dir}/src/kiss_fft.c" "${noise_lpc}")
target_include_directories(tuomeng_rnnoise PRIVATE "${noise_dir}/include" "${noise_dir}/src")
target_compile_definitions(tuomeng_rnnoise PRIVATE _USE_MATH_DEFINES
  _CRT_SECURE_NO_WARNINGS)
set_target_properties(tuomeng_rnnoise PROPERTIES C_STANDARD 11)
set_property(SOURCE "${CMAKE_CURRENT_LIST_DIR}/acoustic_processor.cpp"
  APPEND PROPERTY INCLUDE_DIRECTORIES "${noise_dir}/include")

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
target_link_libraries(tuomeng_apm PRIVATE tuomeng_rnnoise absl::base absl::flags absl::strings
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
file(READ "${noise_dir}/COPYING" notice)
file(APPEND "${apm_notices}" "\nXiph RNNoise 0.1.1\n${notice}\n")
