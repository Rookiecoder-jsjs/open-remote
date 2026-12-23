# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

cmake_minimum_required(VERSION 3.16)
project(openremote_linux_worker LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

find_package(Threads REQUIRED)
find_package(ZLIB REQUIRED)
find_package(PkgConfig REQUIRED)

pkg_check_modules(X11 REQUIRED x11 xext xdamage xrandr xtst xfixes)

set(OPENREMOTE_FFMPEG_SDK "" CACHE PATH "Path to LGPL FFmpeg Linux SDK (with include/ and lib/)")
if(NOT OPENREMOTE_FFMPEG_SDK AND DEFINED OPENREMOTE_FFMPEG_DIR)
  set(OPENREMOTE_FFMPEG_SDK "${OPENREMOTE_FFMPEG_DIR}")
endif()

set(WORKER_SOURCES
  linux_ffmpeg.cpp
  linux_x11_capture.cpp
  linux_x11_input.cpp
  linux_x11_cursor.cpp
  linux_x11_clipboard.cpp
  linux_audio.cpp
  linux_worker_main.cpp
)

add_executable(open-remote-linux-worker ${WORKER_SOURCES})
target_include_directories(open-remote-linux-worker PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${X11_INCLUDE_DIRS}
)
target_link_libraries(open-remote-linux-worker PRIVATE
  ${X11_LIBRARIES}
  ZLIB::ZLIB
  Threads::Threads
  ${CMAKE_DL_LIBS}
)
target_compile_options(open-remote-linux-worker PRIVATE
  -Wall -Wextra -Wno-unused-parameter
  ${X11_CFLAGS_OTHER}
)

if(OPENREMOTE_FFMPEG_SDK AND EXISTS "${OPENREMOTE_FFMPEG_SDK}/include/libavcodec/avcodec.h")
  message(STATUS "Using OpenRemote LGPL FFmpeg SDK: ${OPENREMOTE_FFMPEG_SDK}")
  target_compile_definitions(open-remote-linux-worker PRIVATE OPENREMOTE_FFMPEG_SDK=1)
  target_include_directories(open-remote-linux-worker PRIVATE "${OPENREMOTE_FFMPEG_SDK}/include")
else()
  message(WARNING "OPENREMOTE_FFMPEG_SDK not set or missing headers; FFmpeg video encoding disabled at build time")
endif()

enable_testing()
add_executable(linux_worker_test
  linux_worker_test.cpp
  linux_x11_capture.cpp
  linux_x11_cursor.cpp
  linux_x11_input.cpp
  linux_ffmpeg.cpp
)
target_include_directories(linux_worker_test PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${X11_INCLUDE_DIRS}
)
target_link_libraries(linux_worker_test PRIVATE
  ${X11_LIBRARIES}
  ZLIB::ZLIB
  Threads::Threads
  ${CMAKE_DL_LIBS}
)
target_compile_options(linux_worker_test PRIVATE
  -Wall -Wextra -Wno-unused-parameter
  ${X11_CFLAGS_OTHER}
)
if(OPENREMOTE_FFMPEG_SDK AND EXISTS "${OPENREMOTE_FFMPEG_SDK}/include/libavcodec/avcodec.h")
  target_compile_definitions(linux_worker_test PRIVATE OPENREMOTE_FFMPEG_SDK=1)
  target_include_directories(linux_worker_test PRIVATE "${OPENREMOTE_FFMPEG_SDK}/include")
endif()
add_test(NAME linux_worker_test COMMAND linux_worker_test)

option(OPENREMOTE_WAYLAND "Enable Wayland screencopy and virtual input" ON)
add_library(linux_desktop STATIC linux_desktop.cpp)
target_compile_options(linux_desktop PRIVATE -Wall -Wextra)
if(OPENREMOTE_WAYLAND)
  pkg_check_modules(WAYLAND IMPORTED_TARGET wayland-client>=1.20 xkbcommon)
  find_program(WAYLAND_SCANNER wayland-scanner)
  if(WAYLAND_FOUND AND WAYLAND_SCANNER)
    foreach(protocol wlr-screencopy wlr-virtual-pointer virtual-keyboard)
      set(xml "${CMAKE_CURRENT_SOURCE_DIR}/protocols/${protocol}-unstable-v1.xml")
      set(base "${CMAKE_CURRENT_BINARY_DIR}/${protocol}")
      add_custom_command(OUTPUT "${base}.h" "${base}.c"
        COMMAND "${WAYLAND_SCANNER}" client-header "${xml}" "${base}.h"
        COMMAND "${WAYLAND_SCANNER}" private-code "${xml}" "${base}.c"
        DEPENDS "${xml}" VERBATIM)
      target_sources(linux_desktop PRIVATE "${base}.h" "${base}.c")
    endforeach()
    target_sources(linux_desktop PRIVATE linux_wayland.cpp)
    target_include_directories(linux_desktop PRIVATE ${CMAKE_CURRENT_BINARY_DIR})
    target_compile_definitions(linux_desktop PRIVATE OPENREMOTE_WAYLAND=1)
    target_link_libraries(linux_desktop PRIVATE PkgConfig::WAYLAND)
  else()
    message(WARNING "Wayland host disabled: install libwayland-dev, libwayland-bin and libxkbcommon-dev")
  endif()
endif()
target_link_libraries(open-remote-linux-worker PRIVATE linux_desktop)
target_link_libraries(linux_worker_test PRIVATE linux_desktop)

option(OPENREMOTE_X265_444 "Allow local system x265 for manual HEVC 4:4:4" OFF)
if(OPENREMOTE_X265_444)
  find_path(X265_HEADERS x265.h REQUIRED)
  foreach(target open-remote-linux-worker linux_worker_test)
    target_compile_definitions(${target} PRIVATE OPENREMOTE_X265_444=1)
    target_include_directories(${target} PRIVATE ${X265_HEADERS})
  endforeach()
endif()

# Optional. A missing driver, GPU format or compositor capability uses SHM.
option(OPENREMOTE_DMABUF "Enable Wayland DMA-BUF to VAAPI conversion" ON)
if(OPENREMOTE_DMABUF AND OPENREMOTE_WAYLAND AND WAYLAND_FOUND AND WAYLAND_SCANNER AND OPENREMOTE_FFMPEG_SDK)
  pkg_check_modules(GPU IMPORTED_TARGET gbm egl glesv2 libdrm)
  find_path(VA_HEADERS va/va.h)
  find_library(VA_LIB NAMES va libva.so.2)
  find_file(DMABUF_XML linux-dmabuf-v1.xml PATH_SUFFIXES share/wayland-protocols/stable/linux-dmabuf)
  if(GPU_FOUND AND VA_HEADERS AND VA_LIB AND DMABUF_XML)
    add_custom_command(OUTPUT linux-dmabuf.h linux-dmabuf.c
      COMMAND "${WAYLAND_SCANNER}" client-header "${DMABUF_XML}" linux-dmabuf.h
      COMMAND "${WAYLAND_SCANNER}" private-code "${DMABUF_XML}" linux-dmabuf.c
      DEPENDS "${DMABUF_XML}" VERBATIM)
    target_sources(linux_desktop PRIVATE linux-dmabuf.h linux-dmabuf.c linux_dma.cpp)
    target_include_directories(linux_desktop PRIVATE "${VA_HEADERS}")
    target_compile_definitions(linux_desktop PUBLIC OPENREMOTE_DMABUF=1)
    target_link_libraries(linux_desktop PUBLIC PkgConfig::GPU "${VA_LIB}")
    message(STATUS "Wayland DMA-BUF / VAAPI enabled")
  endif()
endif()
