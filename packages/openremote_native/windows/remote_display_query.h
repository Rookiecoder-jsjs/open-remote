// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include <cstdint>
#include <set>
#include <tuple>
#include <vector>

namespace openremote_native::virtual_display {

// QDC_ALL_PATHS can list the same connector with several source IDs.
// Count targets by adapter LUID and target ID, independently of the source.
using DisplayTargets = std::set<std::tuple<std::int32_t, std::uint32_t, std::uint32_t>>;

// Windows can remember all four outputs as detached, especially alongside
// another virtual adapter. Once they are stable, try extending the desktop
// once. A failed attempt leaves the usual PnP wait and fallback in charge.
class IdleDisplayOutputs {
 public:
  bool ShouldAttach(const DisplayTargets& targets, bool idle) {
    if (tried_) return false;
    if (!idle || targets.size() != 4) {
      previous_.clear();
      return false;
    }
    if (previous_ != targets) {
      previous_ = targets;
      stable_ = 0;
      return false;
    }
    if (++stable_ < 6) return false;  // Six 150 ms intervals, as for active outputs.
    tried_ = true;
    return true;
  }

 private:
  DisplayTargets previous_;
  int stable_ = 0;
  bool tried_ = false;
};

// The two counts are capacities on input and actual lengths on success.
template <class Path, class Mode, class Query>
long ReadDisplayConfig(std::uint32_t paths, std::uint32_t modes, std::vector<Path>& path_buffer,
                       std::vector<Mode>& mode_buffer, Query query) {
  // Even with no active paths, QueryDisplayConfig rejects null arrays.
  // Still perform the query so a hotplug or an API error is not lost.
  if (!paths) paths = 1;
  if (!modes) modes = 1;
  path_buffer.resize(paths);
  mode_buffer.resize(modes);
  const long result = query(&paths, path_buffer.data(), &modes, mode_buffer.data());
  if (result == 0) {
    path_buffer.resize(paths);
    mode_buffer.resize(paths ? modes : 0);
  }
  return result;
}

}  // namespace openremote_native::virtual_display
