# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

set(NATIVE "${CMAKE_CURRENT_SOURCE_DIR}/../../../../packages/openremote_native/linux")
set(SDK "$ENV{OPENREMOTE_FFMPEG_DIR}")
if(NOT SDK)
  set(SDK "${NATIVE}/../../../.build/linux-ffmpeg/out")
endif()
if(NOT EXISTS "${SDK}/include/libavcodec/avcodec.h")
  message(FATAL_ERROR "Run scripts/build-linux-ffmpeg.sh or set OPENREMOTE_FFMPEG_DIR")
endif()
pkg_check_modules(MEDIA REQUIRED IMPORTED_TARGET epoxy libdrm libva opus)
pkg_check_modules(AVAHI REQUIRED IMPORTED_TARGET avahi-client avahi-glib)
target_compile_features(${BINARY_NAME} PRIVATE cxx_std_17)
target_sources(${BINARY_NAME} PRIVATE desktop.cc lan_discovery.cc "${NATIVE}/linux_viewer.cpp"
  "${NATIVE}/linux_microphone.cpp" "${NATIVE}/linux_microphone_channel.cpp")
target_include_directories(${BINARY_NAME} PRIVATE "${NATIVE}" "${SDK}/include")
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::MEDIA PkgConfig::AVAHI ${CMAKE_DL_LIBS}
  "${SDK}/lib/libavcodec.so" "${SDK}/lib/libavutil.so" "${SDK}/lib/libswscale.so")
set_target_properties(${BINARY_NAME} PROPERTIES INSTALL_RPATH "$ORIGIN/lib;$ORIGIN/ffmpeg/lib")
