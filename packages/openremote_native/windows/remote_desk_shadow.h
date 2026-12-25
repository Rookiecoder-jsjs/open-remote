// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_DESK_SHADOW_H_
#define OPENREMOTE_NATIVE_REMOTE_DESK_SHADOW_H_

#include <atomic>
#include <string>
#include <string_view>

namespace openremote_native {

// Local diagnostics only. Neither these observations nor the reply from the
// service may decide whether an operation runs.
enum class DeskMode { Unknown, Pending, View, Control, Denied, Ended };

constexpr DeskMode ObservedMode(std::string_view mode) {
  if (mode == "control") return DeskMode::Control;
  if (mode == "view") return DeskMode::View;
  if (mode == "deny") return DeskMode::Denied;
  return DeskMode::Unknown;
}

struct DeskObservation {
  DeskMode approval;
  DeskMode session;

  static constexpr const char* Label(DeskMode mode) {
    switch (mode) {
      case DeskMode::Pending: return "pending";
      case DeskMode::View: return "view";
      case DeskMode::Control: return "control";
      case DeskMode::Denied: return "deny";
      case DeskMode::Ended: return "ended";
      default: return "unknown";
    }
  }

  std::string Json() const {
    return std::string("{\"approval\":\"") + Label(approval) + "\",\"session\":\"" + Label(session) + "\"}";
  }
};

// Observations are optional diagnostics. A protected operation separately
// requires the service-issued reference; never send it as a legacy command.
inline std::string ServiceRequest(const std::string& operation, const DeskObservation* observation,
                                  std::string_view lease = {}) {
  std::string request;
  if (!lease.empty()) {
    if (lease.size() != 32 || lease.find_first_not_of("0123456789abcdef") != std::string_view::npos) return {};
    request = "{\"version\":3,\"lease\":\"" + std::string(lease) + "\",\"request\":" + operation;
  } else {
    if (observation) return {};
    request = "{\"version\":2,\"request\":" + operation;
  }
  if (observation) request += ",\"observation\":" + observation->Json();
  request += "}\n";
  return request;
}

// Never log the raw response, IDs or input data, even with a different
// version of the service. An absent field means there is nothing to report.
inline std::string ServiceShadowLog(bool sas, std::string_view result) {
  if (result != "pending" && result != "unavailable" && result != "deny-approval" &&
      result != "deny-session" && result != "deny-ended") return {};
  return std::string("auth-shadow ") + (sas ? "sas" : "desktop") + " old=allow new=" + std::string(result);
}

// One observer per DeskLink. The main thread confirms/closes the session,
// while input can also arrive on the reader thread. No timers, retries or
// per-input logging. A recycled agent gets a fresh observer.
class DeskShadow {
 public:
  explicit DeskShadow(DeskMode approval) : approval_(approval) {}

  DeskObservation Snapshot() const {
    const auto session = session_.load();
    return {approval_, session != DeskMode::Ended && recovering_ ? DeskMode::Pending : session};
  }

  void Activate(DeskMode confirmed, bool unlock) {
    // End is terminal, including when a late capture event is in flight.
    if (session_ == DeskMode::Ended) return;
    unlock_ = unlock;
    session_ = confirmed;
  }
  void End() { session_ = DeskMode::Ended; }
  void Recovering(bool active) { recovering_ = active; }

  // Called after the existing permission check. Compare once more at
  // activation, since a multi-screen reservation precedes confirmation.
  const char* Difference(bool control, std::string_view kind) {
    const bool activation = kind == "connected";
    const bool unlock = kind == "unlock-request";
    if (!activation && !unlock && kind != "input" && kind != "window-focus" && kind != "window-resize") {
      return nullptr;
    }
    const auto mode = Snapshot().session;
    const auto expected = control ? DeskMode::Control : DeskMode::View;
    if (mode == DeskMode::Ended) return Once(1, "auth-shadow control old=allow new=deny-ended");
    if (mode == DeskMode::Pending) return Once(2, "auth-shadow control old=allow new=pending");
    if (mode == DeskMode::Unknown || approval_ == DeskMode::Unknown) {
      return Once(4, "auth-shadow session old=allow new=unavailable");
    }
    if (mode != expected || approval_ != expected || (!activation && !control)) {
      return Once(8, "auth-shadow session old=allow new=deny-mode");
    }
    // Account eligibility is specific to secure unlock. LAN and temporary
    // assistance must not require an account for ordinary desktop control.
    if (unlock && !unlock_) return Once(16, "auth-shadow unlock old=allow new=deny-scope");
    return nullptr;
  }

 private:
  const char* Once(unsigned bit, const char* message) {
    if (reported_.load() & bit) return nullptr;
    return (reported_.fetch_or(bit) & bit) ? nullptr : message;
  }
  const DeskMode approval_;
  std::atomic<DeskMode> session_{DeskMode::Pending};
  std::atomic<bool> unlock_{false};
  std::atomic<bool> recovering_{false};
  std::atomic<unsigned> reported_{0};
};

}  // namespace openremote_native
#endif
