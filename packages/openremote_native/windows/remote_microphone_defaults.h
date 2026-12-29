// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_MICROPHONE_DEFAULTS_H_
#define OPENREMOTE_NATIVE_REMOTE_MICROPHONE_DEFAULTS_H_

#include <array>
#include <cstddef>
#include <functional>
#include <mutex>
#include <string>

namespace openremote_native {

// Track playback and recording separately. A disabled duplicate must not
// hide a working endpoint, and a disabled direction never needs a reinstall.
struct CableEndpoints {
  struct Direction {
    bool active = false;
    bool disabled = false;
    bool unplugged = false;
  };
  Direction playback, recording;

  bool ready() const { return playback.active && recording.active; }
  const char* issue(bool default_playback, bool restart) const {
    if (ready()) return default_playback ? "windows-virtual-device-default-output" : nullptr;
    if ((!playback.active && playback.disabled) || (!recording.active && recording.disabled)) {
      return "mic-cable-disabled";
    }
    if (restart) return "windows-virtual-device-restart-required";
    if (playback.active || recording.active || playback.unplugged || recording.unplugged) return "mic-cable-partial";
    return "windows-virtual-device-missing";
  }
};

// Shares the temporary capture defaults between concurrent microphone players.
class RemoteMicrophoneDefaults {
 public:
  static constexpr size_t kRoleCount = 3;
  using Defaults = std::array<std::wstring, kRoleCount>;
  using Read = std::function<Defaults()>;
  using Select = std::function<bool(size_t, const std::wstring&)>;

  bool Acquire(const std::wstring& cable, const Read& read, const Select& select) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (users_ != 0 && cable_ != cable) return false;
    if (users_++ != 0) return true;

    cable_ = cable;
    // Snapshot all roles before any write, since Windows can group some defaults.
    previous_ = read();
    std::array<bool, kRoleCount> selected{};
    for (size_t role = 0; role < previous_.size(); ++role) {
      if (!previous_[role].empty() && previous_[role] != cable_) {
        selected[role] = select(role, cable_);
      }
    }
    const auto current = read();
    for (size_t role = 0; role < previous_.size(); ++role) {
      if (previous_[role] == cable_ || (!selected[role] && current[role] != cable_)) {
        previous_[role].clear();
      }
    }
    return true;
  }

  void Release(const Read& read, const Select& select) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (users_ == 0 || --users_ != 0) return;
    const auto current = read();
    for (size_t role = 0; role < previous_.size(); ++role) {
      if (!previous_[role].empty() && current[role] == cable_) {
        select(role, previous_[role]);
      }
    }
    previous_ = {};
    cable_.clear();
  }

 private:
  std::mutex mutex_;
  size_t users_ = 0;
  std::wstring cable_;
  Defaults previous_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_MICROPHONE_DEFAULTS_H_
