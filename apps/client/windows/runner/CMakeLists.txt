cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "chat_clipboard.cpp"
  "default_audio_devices.cpp"
  "echo_test.cpp"
  "windows_cue.cpp"
  "playback_suppression.cpp"
  "physical_interfaces.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})
if(TUOMENG_USE_APM)
  include(audio_processing.cmake)
  target_sources(${BINARY_NAME} PRIVATE "wasapi_microphone.cpp")
  target_link_libraries(${BINARY_NAME} PRIVATE tuomeng_apm)
  target_compile_definitions(${BINARY_NAME} PRIVATE TUOMENG_USE_APM)
  if(NOT CMAKE_CROSSCOMPILING)
    # This executable neither touches devices nor ships in the application.
    add_executable(test_capture_chain EXCLUDE_FROM_ALL
      "${CMAKE_CURRENT_SOURCE_DIR}/../../../../packaging/windows/test-acoustic-processor.cpp")
    target_include_directories(test_capture_chain PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_link_libraries(test_capture_chain PRIVATE tuomeng_apm)
    target_compile_definitions(test_capture_chain PRIVATE NOMINMAX TUOMENG_USE_APM)
    set_target_properties(test_capture_chain PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/native-tests")
    add_custom_command(TARGET test_capture_chain POST_BUILD
      COMMAND $<TARGET_FILE:test_capture_chain>
      COMMENT "Verifying echo, double talk, gain, long pauses and delay changes"
      VERBATIM)
    add_dependencies(${BINARY_NAME} test_capture_chain)
  endif()
else()
  target_sources(${BINARY_NAME} PRIVATE "microphone_gain.cpp")
endif()
set_source_files_properties(microphone_gain.cpp wasapi_microphone.cpp PROPERTIES
  COMPILE_DEFINITIONS "RTC_DESKTOP_DEVICE;_USE_MATH_DEFINES")

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib" "ole32.lib" "iphlpapi.lib" "advapi32.lib")
target_link_libraries(${BINARY_NAME} PRIVATE "windowscodecs.lib" "shell32.lib" "cfgmgr32.lib" "sapi.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
