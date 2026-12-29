// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_SERVICE_POLICY_H_
#define OPENREMOTE_NATIVE_REMOTE_SERVICE_POLICY_H_

#include <atomic>
#include <string_view>

#include "remote_json.h"

namespace openremote_native::service_pipe {

enum class Issue { None, Absent, NotReady, Transport, Version, Caller, Peer, Rejected, Desktop, DisplayNotReady, DisplayChange };

// Retry only the acquisition step. Even a failed write may have delivered
// a complete command. Never call exchange again, including on an empty reply.
template <typename Open, typename Wait, typename Exchange>
Issue TryCall(Open open, Wait wait, Exchange exchange) {
  for (unsigned attempt = 0;; ++attempt) {
    const Issue result = open();
    if (result == Issue::None) return exchange();
    if (result != Issue::NotReady || attempt == 4) return result;
    wait(75u << attempt);  // 75 + 150 + 300 + 600 ms in total.
  }
}

inline Issue CheckReply(std::string_view line, int expected_version = 2) {
  if (line.empty() || line.size() > 4096 || line.find('\n') != line.size() - 1) return Issue::Transport;
  const auto parsed = json::Parse(line);
  const auto* map = parsed ? std::get_if<flutter::EncodableMap>(&*parsed) : nullptr;
  if (!map) return Issue::Transport;
  const auto* version = json::Field(*map, "version");
  const auto* number = version ? std::get_if<int32_t>(version) : nullptr;
  if (!number || *number <= 0) return Issue::Transport;
  if (*number != expected_version) return Issue::Version;
  if (!json::Field(*map, "error") && !json::Field(*map, "code")) return Issue::None;
  if (json::Str(*map, "error").empty()) return Issue::Transport;
  const auto code = json::Str(*map, "code");
  if (code == "caller_not_current") return Issue::Caller;
  if (code == "incompatible_version") return Issue::Version;
  if (code == "stopping") return Issue::NotReady;
  if (code == "display_not_ready") return Issue::DisplayNotReady;
  if (code == "display_change_failed") return Issue::DisplayChange;
  if (code == "desktop_unavailable") return Issue::Desktop;
  // Older v2 helpers used the same update message for several unrelated
  // failures. Neither that string nor a broken pipe proves a version mismatch.
  return Issue::Rejected;
}

class Notices {
 public:
  bool Begin(Issue issue, bool cleanup) {
    if (issue == Issue::None || issue == Issue::Absent) return false;
    if (cleanup && issue != Issue::Version && issue != Issue::Peer && issue != Issue::Caller) return false;
    const unsigned bit = 1u << static_cast<unsigned>(issue);
    if (open_.exchange(true)) return false;
    if (shown_.fetch_or(bit) & bit) {
      End();
      return false;
    }
    return true;
  }
  void End() { open_ = false; }

 private:
  std::atomic<bool> open_{false};
  std::atomic<unsigned> shown_{0};
};

}  // namespace openremote_native::service_pipe
#endif
