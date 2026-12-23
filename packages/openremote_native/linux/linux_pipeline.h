// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once
#include "linux_json.h"
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <functional>
#include <mutex>
#include <thread>
#include <vector>

namespace openremote_linux {
using FrameClock = std::chrono::steady_clock;
inline double ElapsedMs(FrameClock::time_point start) {
  return std::chrono::duration<double, std::milli>(FrameClock::now()-start).count();
}

// Exactly one in-flight encode, no FIFO. The producer may acquire the other
// surface while this thread converts, encodes and writes the previous frame.
class EncodeLane {
  std::mutex mu;
  std::condition_variable changed;
  std::function<void()> task;
  bool stopping = false;
  std::thread worker;
  void Run() {
    std::unique_lock lock(mu);
    for (;;) {
      changed.wait(lock, [&]{ return task || stopping; });
      if (stopping) break;
      lock.unlock();
      task();
      lock.lock();
      task = {};
      changed.notify_all();
    }
  }
 public:
  EncodeLane() : worker([this]{ Run(); }) {}
  void Wait() {
    std::unique_lock lock(mu);
    changed.wait(lock, [&]{ return !task; });
  }
  void Submit(std::function<void()> next) {
    std::unique_lock lock(mu);
    changed.wait(lock, [&]{ return !task; });
    task = std::move(next);
    changed.notify_all();
  }
  ~EncodeLane() {
    Wait();
    { std::lock_guard lock(mu); stopping = true; }
    changed.notify_all();
    worker.join();
  }
};

struct FrameTiming {
  double capture = -1, wait = 0, convert = 0, upload = 0, encode = 0, write = 0;
};
struct StageStats {
  FrameClock::time_point start = FrameClock::now();
  std::vector<FrameTiming> samples;
  int dmaFrames = 0;
  void Add(FrameWriter& writer, FrameTiming t, bool dma) {
    samples.push_back(t);
    dmaFrames += dma;
    const double seconds = ElapsedMs(start) / 1000;
    if (seconds < 1) return;
    auto avg = [&](double FrameTiming::*field) {
      double sum = 0;
      int count = 0;
      for (auto& f: samples) if (f.*field >= 0) { sum += f.*field; ++count; }
      return count ? sum/count : -1.0;
    };
    const double capture = avg(&FrameTiming::capture);
    const double convert = avg(&FrameTiming::convert), upload = avg(&FrameTiming::upload);
    const double encode = avg(&FrameTiming::encode), write = avg(&FrameTiming::write);
    JsonObject stats{{"kind","frame-stats"}, {"presentFps", samples.size()/seconds},
                     {"encodeMs",convert+upload+encode+write}};
    if (capture >= 0) stats["captureMs"] = capture;
    writer.WriteJson(stats);
    std::vector<double> total;
    for (auto& f: samples)
      total.push_back(std::max(0.0,f.capture)+f.wait+f.convert+f.upload+f.encode+f.write);
    std::sort(total.begin(),total.end());
    std::fprintf(stderr,"linux-video n=%zu dma=%d ms capture=%.2f wait=%.2f convert=%.2f upload=%.2f encode=%.2f ipc=%.2f p50=%.2f p95=%.2f\n",
        samples.size(),dmaFrames,capture,avg(&FrameTiming::wait),convert,upload,encode,write,
        total[(total.size()-1)/2],total[(total.size()*95-1)/100]);
    samples.clear();
    dmaFrames = 0;
    start = FrameClock::now();
  }
};
} // namespace openremote_linux
