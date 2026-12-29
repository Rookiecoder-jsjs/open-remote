// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Native multi-touch injection for Windows via InitializeTouchInjection and
// InjectTouchInput (up to 10 concurrent contacts), with a portable core state
// machine so lifecycle invariants can be verified in cross-platform unit tests.
#ifndef OPENREMOTE_NATIVE_REMOTE_TOUCH_H_
#define OPENREMOTE_NATIVE_REMOTE_TOUCH_H_

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <map>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#if defined(_WIN32) && !defined(OPENREMOTE_TOUCH_PORTABLE_TEST)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <share.h>
#endif

namespace openremote_native {

inline constexpr uint32_t kMaxTouchContacts = 10;
inline constexpr uint32_t kMaxTouchId = 63;
inline constexpr int32_t kMaxTouchCoord = 65535;
inline constexpr int kTouchKeepAliveMs = 100;
// Windows 11's built-in 3/4-finger touch gesture recognizer swallows tight
// multi-finger clusters when contacts step incrementally through count 3..4
// on their way to a 5-10 finger chord (e.g. Win32 WM_POINTERDOWN bursts or
// natural mobile landings). Coalescing incoming DOWN transitions briefly once
// a chord reaches 3..9 contacts (while active <= 2) lets 5-10 finger chords
// jump cleanly past count 3..4 in one atomic InjectTouchInput frame without
// adding any latency to 1-finger taps/drags or 2-finger pinch/scroll.
inline constexpr int kTouchChordCoalesceMs = 60;

inline int64_t SteadyTouchNowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

inline constexpr int kTouchPhaseDown = 1;
inline constexpr int kTouchPhaseMove = 2;
inline constexpr int kTouchPhaseUp = 3;
inline constexpr int kTouchPhaseCancel = 4;

// Match Win32 POINTER_FLAG_* values identically so the portable state machine
// produces the exact bitmasks passed to InjectTouchInput on Windows.
inline constexpr uint32_t kTouchFlagInRange = 0x00000002u;
inline constexpr uint32_t kTouchFlagInContact = 0x00000004u;
inline constexpr uint32_t kTouchFlagCanceled = 0x00008000u;
inline constexpr uint32_t kTouchFlagDown = 0x00010000u;
inline constexpr uint32_t kTouchFlagUpdate = 0x00020000u;
inline constexpr uint32_t kTouchFlagUp = 0x00040000u;

inline constexpr uint32_t kTouchStateDown = kTouchFlagDown | kTouchFlagInRange | kTouchFlagInContact;
inline constexpr uint32_t kTouchStateUpdate = kTouchFlagUpdate | kTouchFlagInRange | kTouchFlagInContact;
inline constexpr uint32_t kTouchStateUp = kTouchFlagUp;
inline constexpr uint32_t kTouchStateCancel = kTouchFlagUp | kTouchFlagCanceled;

struct TouchRect {
  int32_t left = 0;
  int32_t top = 0;
  int32_t right = 0;
  int32_t bottom = 0;
};

struct TouchContactInput {
  uint32_t id = 0;
  int phase = 0;
  int32_t x = 0;
  int32_t y = 0;
  TouchRect bounds{};
};

struct TouchInjectContact {
  uint32_t id = 0;  // Always mapped into [0, kMaxTouchContacts - 1] for Win32.
  uint32_t flags = 0;
  int32_t x = 0;
  int32_t y = 0;
  TouchRect contact_rect{};
};

inline std::pair<int32_t, int32_t> MapNormalizedTouchPoint(int32_t x16, int32_t y16, const TouchRect& bounds) {
  const int32_t width = bounds.right - bounds.left;
  const int32_t height = bounds.bottom - bounds.top;
  if (width <= 0 || height <= 0) return {bounds.left, bounds.top};
  const double nx = (std::clamp)(static_cast<double>(x16) / static_cast<double>(kMaxTouchCoord), 0.0, 1.0);
  const double ny = (std::clamp)(static_cast<double>(y16) / static_cast<double>(kMaxTouchCoord), 0.0, 1.0);
  const int32_t px = bounds.left + static_cast<int32_t>(std::lround(nx * static_cast<double>(width - 1)));
  const int32_t py = bounds.top + static_cast<int32_t>(std::lround(ny * static_cast<double>(height - 1)));
  return {
      (std::clamp)(px, bounds.left, bounds.right - 1),
      (std::clamp)(py, bounds.top, bounds.bottom - 1),
  };
}

inline TouchRect MakeTouchContactRect(int32_t px, int32_t py, const TouchRect& bounds) {
  constexpr int32_t kRadius = 2;
  TouchRect rc{px - kRadius, py - kRadius, px + kRadius, py + kRadius};
  if (bounds.right - bounds.left >= 2 && bounds.bottom - bounds.top >= 2) {
    const int32_t max_x = bounds.right - 1;
    const int32_t max_y = bounds.bottom - 1;
    rc.left = (std::clamp)(rc.left, bounds.left, max_x);
    rc.right = (std::clamp)(rc.right, bounds.left, max_x);
    rc.top = (std::clamp)(rc.top, bounds.top, max_y);
    rc.bottom = (std::clamp)(rc.bottom, bounds.top, max_y);
    if (rc.right <= rc.left) {
      if (rc.left < max_x) {
        rc.right = rc.left + 1;
      } else {
        rc.left = max_x - 1;
        rc.right = max_x;
      }
    }
    if (rc.bottom <= rc.top) {
      if (rc.top < max_y) {
        rc.bottom = rc.top + 1;
      } else {
        rc.top = max_y - 1;
        rc.bottom = max_y;
      }
    }
    return rc;
  }
  if (rc.right <= rc.left) {
    rc.left = px;
    rc.right = px + 1;
  }
  if (rc.bottom <= rc.top) {
    rc.top = py;
    rc.bottom = py + 1;
  }
  return rc;
}

class TouchInjectionBackend {
 public:
  virtual ~TouchInjectionBackend() = default;
  virtual bool CheckDesktopChanged() { return false; }
  virtual bool Initialize(uint32_t max_contacts) = 0;
  virtual bool Inject(const std::vector<TouchInjectContact>& contacts) = 0;
};

// Maintains Win32 InjectTouchInput invariants:
// - Maps external contact IDs (0..63) to bounded Win32 pointerId slots (0..9).
// - Every InjectTouchInput call includes all currently active contacts.
// - Strict per-pointerId transitions (DOWN -> UPDATE* -> UP / UP|CANCELED),
//   preserving the contact's last valid location on UP/CANCELED.
// - Splits UP+DOWN swaps when all 10 slots are occupied so no call exceeds 10.
// - Cancels every active contact cleanly on whole-group cancel, release,
//   desktop switch, or injection failure so no stuck finger remains.
class TouchStateMachine {
 public:
  explicit TouchStateMachine(TouchInjectionBackend* backend,
                             std::function<int64_t()> clock = SteadyTouchNowMs)
      : backend_(backend), clock_(std::move(clock)) {}

  bool HasActive() const { return !active_.empty(); }
  bool HasPendingChord() const { return !pending_chord_.empty(); }
  size_t ActiveCount() const { return active_.size(); }

  int NextTimerMs() const {
    if (!pending_chord_.empty()) {
      const int64_t remaining = chord_deadline_ms_ - NowMs();
      return remaining <= 1 ? 1 : static_cast<int>(remaining);
    }
    return active_.empty() ? 0 : kTouchKeepAliveMs;
  }

  std::optional<uint32_t> SlotForExternalId(uint32_t external_id) const {
    const auto it = active_.find(external_id);
    if (it == active_.end()) return std::nullopt;
    return it->second.slot;
  }

  bool CancelAll() {
    ClearPendingChord();
    if (active_.empty()) return true;
    std::vector<TouchInjectContact> batch;
    batch.reserve(active_.size());
    for (const auto& [_, contact] : active_) {
      batch.push_back(BuildEntry(kTouchStateCancel, contact));
    }
    ClearActive();
    if (!backend_ || !initialized_) return false;
    const bool ok = backend_->Inject(batch);
    if (!ok) initialized_ = false;
    return ok;
  }

  bool FlushPendingChord() {
    if (pending_chord_.empty()) return true;
    std::vector<TouchContactInput> queued;
    queued.reserve(pending_chord_.size());
    for (const auto& [_, c] : pending_chord_) queued.push_back(c);
    ClearPendingChord();
    return ApplyImmediate(queued);
  }

  bool FlushPendingIfDue() {
    if (pending_chord_.empty() || NowMs() < chord_deadline_ms_) return true;
    return FlushPendingChord();
  }

  bool Tick() {
    if (!pending_chord_.empty()) {
      if (NowMs() >= chord_deadline_ms_) return FlushPendingChord();
      return true;
    }
    return KeepAlive();
  }

  bool KeepAlive() {
    if (!pending_chord_.empty()) {
      if (NowMs() >= chord_deadline_ms_) return FlushPendingChord();
      return true;
    }
    if (active_.empty() || !backend_) return true;
    if (backend_->CheckDesktopChanged()) {
      ClearActive();
      ClearPendingChord();
      initialized_ = false;
      return false;
    }
    if (!EnsureInitialized()) {
      ClearActive();
      return false;
    }
    std::vector<TouchInjectContact> batch;
    batch.reserve(active_.size());
    for (const auto& [_, contact] : active_) {
      batch.push_back(BuildEntry(kTouchStateUpdate, contact));
    }
    if (!backend_->Inject(batch)) {
      ClearActive();
      initialized_ = false;
      return false;
    }
    return true;
  }

  bool ApplyFrame(const std::vector<TouchContactInput>& incoming, bool cancel_all) {
    if (cancel_all) return CancelAll();
    if (incoming.empty() || !backend_) return true;
    if (backend_->CheckDesktopChanged()) {
      ClearActive();
      ClearPendingChord();
      initialized_ = false;
    }

    // Deduplicate and sanitize incoming contacts.
    std::map<uint32_t, TouchContactInput> by_id;
    for (const auto& c : incoming) {
      if (c.id > kMaxTouchId || c.phase < kTouchPhaseDown || c.phase > kTouchPhaseCancel) continue;
      by_id[c.id] = c;
    }
    if (by_id.empty()) return true;

    // Chord coalescing only applies while <= 2 contacts are committed to Win32:
    // - 1-finger and 2-finger downs bypass coalescing completely (0 ms latency).
    // - Once a frame brings total contacts into [3, kMaxTouchContacts - 1]
    //   without ending any contact, hold briefly (kTouchChordCoalesceMs) so
    //   remaining fingers of a 5-10 finger chord merge into one atomic
    //   InjectTouchInput call instead of stepping through Windows 11's
    //   3/4-finger system gesture trap.
    // - Reaching kMaxTouchContacts (10) flushes immediately.
    // - Any UP/CANCEL or duplicate DOWN flushes pending downs first in order.
    if (active_.size() <= 2) {
      bool can_coalesce = true;
      for (const auto& [id, c] : by_id) {
        if (c.phase == kTouchPhaseUp || c.phase == kTouchPhaseCancel) {
          can_coalesce = false;
          break;
        }
        if (c.phase == kTouchPhaseDown && (active_.count(id) > 0 || pending_chord_.count(id) > 0)) {
          can_coalesce = false;
          break;
        }
        if (c.phase == kTouchPhaseMove && active_.count(id) == 0 && pending_chord_.count(id) == 0) {
          can_coalesce = false;
          break;
        }
      }
      if (can_coalesce) {
        size_t projected_new = 0;
        for (const auto& [id, c] : pending_chord_) {
          if (c.phase == kTouchPhaseDown && active_.count(id) == 0) ++projected_new;
        }
        for (const auto& [id, c] : by_id) {
          if (c.phase == kTouchPhaseDown && active_.count(id) == 0 && pending_chord_.count(id) == 0) {
            ++projected_new;
          }
        }
        const size_t projected_total = active_.size() + projected_new;
        if (projected_total >= 3 && projected_total < kMaxTouchContacts) {
          if (pending_chord_.empty()) {
            chord_deadline_ms_ = NowMs() + kTouchChordCoalesceMs;
          }
          for (const auto& [id, c] : by_id) {
            auto it = pending_chord_.find(id);
            if (it != pending_chord_.end() && it->second.phase == kTouchPhaseDown && c.phase == kTouchPhaseMove) {
              TouchContactInput updated = c;
              updated.phase = kTouchPhaseDown;
              it->second = updated;
            } else {
              pending_chord_[id] = c;
            }
          }
          if (NowMs() >= chord_deadline_ms_) {
            return FlushPendingChord();
          }
          return true;
        }
        if (!pending_chord_.empty() && projected_total >= kMaxTouchContacts) {
          for (const auto& [id, c] : by_id) {
            auto it = pending_chord_.find(id);
            if (it != pending_chord_.end() && it->second.phase == kTouchPhaseDown && c.phase == kTouchPhaseMove) {
              TouchContactInput updated = c;
              updated.phase = kTouchPhaseDown;
              it->second = updated;
            } else {
              pending_chord_[id] = c;
            }
          }
          return FlushPendingChord();
        }
      }
    }

    if (!pending_chord_.empty()) {
      if (!FlushPendingChord()) return false;
    }
    return ApplyImmediateMap(std::move(by_id));
  }

 private:
  bool ApplyImmediate(const std::vector<TouchContactInput>& incoming) {
    if (incoming.empty() || !backend_) return true;
    std::map<uint32_t, TouchContactInput> by_id;
    for (const auto& c : incoming) {
      if (c.id > kMaxTouchId || c.phase < kTouchPhaseDown || c.phase > kTouchPhaseCancel) continue;
      by_id[c.id] = c;
    }
    if (by_id.empty()) return true;
    return ApplyImmediateMap(std::move(by_id));
  }

  bool ApplyImmediateMap(std::map<uint32_t, TouchContactInput> by_id) {
    if (by_id.empty() || !backend_) return true;
    if (!EnsureInitialized()) return false;

    // Step 1: If any incoming DOWN reuses an already-active external ID, cancel
    // the old contact first so Win32 never sees an invalid active->DOWN transition.
    std::vector<uint32_t> conflicts;
    for (const auto& [id, c] : by_id) {
      if (c.phase == kTouchPhaseDown && active_.count(id) > 0) {
        conflicts.push_back(id);
      }
    }
    if (!conflicts.empty()) {
      std::vector<TouchInjectContact> pre;
      pre.reserve(active_.size());
      for (const auto& [id, existing] : active_) {
        const bool is_conflict = std::find(conflicts.begin(), conflicts.end(), id) != conflicts.end();
        pre.push_back(BuildEntry(is_conflict ? kTouchStateCancel : kTouchStateUpdate, existing));
      }
      if (!backend_->Inject(pre)) {
        return RecoverAfterFailure(by_id);
      }
      for (const uint32_t id : conflicts) EraseActive(id);
    }

    // Step 2: If active contacts + new DOWN contacts would exceed 10 in one
    // Win32 frame and this frame also ends existing contacts, flush the endings
    // first so the freed slots can serve the new DOWN contacts cleanly.
    size_t new_downs = 0;
    size_t active_endings = 0;
    for (const auto& [id, c] : by_id) {
      if (c.phase == kTouchPhaseDown && active_.count(id) == 0) {
        ++new_downs;
      } else if ((c.phase == kTouchPhaseUp || c.phase == kTouchPhaseCancel) && active_.count(id) > 0) {
        ++active_endings;
      }
    }
    if (active_.size() + new_downs > kMaxTouchContacts && active_endings > 0) {
      std::vector<TouchInjectContact> end_batch;
      end_batch.reserve(active_.size());
      std::vector<uint32_t> ended_ids;
      for (auto& [id, existing] : active_) {
        const auto it = by_id.find(id);
        if (it != by_id.end() && (it->second.phase == kTouchPhaseUp || it->second.phase == kTouchPhaseCancel)) {
          const uint32_t flags = it->second.phase == kTouchPhaseCancel ? kTouchStateCancel : kTouchStateUp;
          end_batch.push_back(BuildEntry(flags, existing));
          ended_ids.push_back(id);
        } else if (it != by_id.end() && it->second.phase == kTouchPhaseMove) {
          existing.x = it->second.x;
          existing.y = it->second.y;
          existing.bounds = it->second.bounds;
          end_batch.push_back(BuildEntry(kTouchStateUpdate, existing));
        } else {
          end_batch.push_back(BuildEntry(kTouchStateUpdate, existing));
        }
      }
      if (!backend_->Inject(end_batch)) {
        return RecoverAfterFailure(by_id);
      }
      for (const uint32_t id : ended_ids) {
        EraseActive(id);
        by_id.erase(id);
      }
    }

    // Step 3: Build the atomic InjectTouchInput snapshot containing every
    // active contact plus any new DOWN contacts (up to kMaxTouchContacts).
    std::vector<TouchInjectContact> batch;
    batch.reserve(kMaxTouchContacts);
    std::map<uint32_t, ActiveContact> next_active = active_;
    uint32_t next_slots = used_slots_;

    for (const auto& [id, existing] : active_) {
      const auto it = by_id.find(id);
      if (it == by_id.end()) {
        batch.push_back(BuildEntry(kTouchStateUpdate, existing));
        continue;
      }
      if (it->second.phase == kTouchPhaseMove) {
        ActiveContact updated{existing.slot, it->second.x, it->second.y, it->second.bounds};
        batch.push_back(BuildEntry(kTouchStateUpdate, updated));
        next_active[id] = updated;
      } else if (it->second.phase == kTouchPhaseUp) {
        // Keep last valid location on UP so InjectTouchInput never rejects a
        // sudden jump on release.
        batch.push_back(BuildEntry(kTouchStateUp, existing));
        next_active.erase(id);
        next_slots &= ~(1u << existing.slot);
      } else if (it->second.phase == kTouchPhaseCancel) {
        batch.push_back(BuildEntry(kTouchStateCancel, existing));
        next_active.erase(id);
        next_slots &= ~(1u << existing.slot);
      } else {
        batch.push_back(BuildEntry(kTouchStateUpdate, existing));
      }
    }

    // Reserve slots currently occupied in this batch (including contacts ending
    // in this same frame, because Win32 forbids duplicate pointerIds in one call).
    uint32_t batch_slots = used_slots_;
    for (const auto& [id, c] : by_id) {
      if (c.phase != kTouchPhaseDown || active_.count(id) > 0) continue;
      if (batch.size() >= kMaxTouchContacts) break;
      const auto slot = AllocSlot(&batch_slots);
      if (!slot) break;
      const ActiveContact fresh{*slot, c.x, c.y, c.bounds};
      batch.push_back(BuildEntry(kTouchStateDown, fresh));
      next_active[id] = fresh;
      next_slots |= (1u << *slot);
    }

    if (batch.empty()) return true;
    if (!backend_->Inject(batch)) {
      return RecoverAfterFailure(by_id);
    }
    active_ = std::move(next_active);
    used_slots_ = next_slots;
    return true;
  }

  struct ActiveContact {
    uint32_t slot = 0;
    int32_t x = 0;
    int32_t y = 0;
    TouchRect bounds{};
  };

  static std::optional<uint32_t> AllocSlot(uint32_t* mask) {
    for (uint32_t s = 0; s < kMaxTouchContacts; ++s) {
      if ((*mask & (1u << s)) == 0) {
        *mask |= (1u << s);
        return s;
      }
    }
    return std::nullopt;
  }

  int64_t NowMs() const { return clock_ ? clock_() : SteadyTouchNowMs(); }

  void ClearActive() {
    active_.clear();
    used_slots_ = 0;
  }

  void ClearPendingChord() {
    pending_chord_.clear();
    chord_deadline_ms_ = 0;
  }

  void EraseActive(uint32_t external_id) {
    const auto it = active_.find(external_id);
    if (it == active_.end()) return;
    if (it->second.slot < kMaxTouchContacts) {
      used_slots_ &= ~(1u << it->second.slot);
    }
    active_.erase(it);
  }

  static TouchInjectContact BuildEntry(uint32_t flags, const ActiveContact& c) {
    TouchInjectContact entry;
    entry.id = c.slot;
    entry.flags = flags;
    entry.x = c.x;
    entry.y = c.y;
    entry.contact_rect = MakeTouchContactRect(c.x, c.y, c.bounds);
    return entry;
  }

  bool EnsureInitialized() {
    if (initialized_) return true;
    if (!backend_ || !backend_->Initialize(kMaxTouchContacts)) return false;
    initialized_ = true;
    return true;
  }

  // If InjectTouchInput fails (e.g. Windows desktop switch or OS timeout),
  // reset local state, reinitialize once, and retry only clean DOWN contacts.
  bool RecoverAfterFailure(const std::map<uint32_t, TouchContactInput>& by_id) {
    ClearActive();
    initialized_ = false;
    if (!EnsureInitialized()) return false;
    std::vector<TouchInjectContact> retry;
    std::map<uint32_t, ActiveContact> next_active;
    uint32_t next_slots = 0;
    for (const auto& [id, c] : by_id) {
      if (c.phase != kTouchPhaseDown) continue;
      if (retry.size() >= kMaxTouchContacts) break;
      const auto slot = AllocSlot(&next_slots);
      if (!slot) break;
      const ActiveContact fresh{*slot, c.x, c.y, c.bounds};
      retry.push_back(BuildEntry(kTouchStateDown, fresh));
      next_active[id] = fresh;
    }
    if (retry.empty()) return false;
    if (!backend_->Inject(retry)) {
      initialized_ = false;
      return false;
    }
    active_ = std::move(next_active);
    used_slots_ = next_slots;
    return true;
  }

  TouchInjectionBackend* backend_ = nullptr;
  std::function<int64_t()> clock_;
  bool initialized_ = false;
  std::map<uint32_t, ActiveContact> active_;
  uint32_t used_slots_ = 0;
  std::map<uint32_t, TouchContactInput> pending_chord_;
  int64_t chord_deadline_ms_ = 0;
};

#if defined(_WIN32) && !defined(OPENREMOTE_TOUCH_PORTABLE_TEST)
class Win32TouchInjector {
 public:
  Win32TouchInjector() : machine_(&backend_) {}
  ~Win32TouchInjector() { CancelAll(); }

  static bool Supported() { return Win32Backend::Supported(); }
  bool HasActive() const { return machine_.HasActive(); }
  bool HasPendingChord() const { return machine_.HasPendingChord(); }
  int NextTimerMs() const { return machine_.NextTimerMs(); }
  size_t ActiveCount() const { return machine_.ActiveCount(); }
  bool ApplyFrame(const std::vector<TouchContactInput>& contacts, bool cancel_all) {
    return machine_.ApplyFrame(contacts, cancel_all);
  }
  bool CancelAll() { return machine_.CancelAll(); }
  bool FlushPendingIfDue() { return machine_.FlushPendingIfDue(); }
  bool Tick() { return machine_.Tick(); }
  bool KeepAlive() { return machine_.KeepAlive(); }

 private:
  class Win32Backend final : public TouchInjectionBackend {
   public:
    using InitFn = BOOL(WINAPI*)(UINT32, DWORD);
    using InjectFn = BOOL(WINAPI*)(UINT32, const POINTER_TOUCH_INFO*);

    Win32Backend() { Resolve(&init_, &inject_); }

    static bool Supported() {
      InitFn init = nullptr;
      InjectFn inject = nullptr;
      Resolve(&init, &inject);
      return init != nullptr && inject != nullptr;
    }

    bool CheckDesktopChanged() override {
      const std::wstring current = CurrentDesktopName();
      if (current.empty() || desktop_name_.empty()) {
        if (!current.empty()) desktop_name_ = current;
        return false;
      }
      if (current == desktop_name_) return false;
      desktop_name_ = current;
      return true;
    }

    bool Initialize(uint32_t max_contacts) override {
      if (!init_ || !inject_) return false;
      desktop_name_ = CurrentDesktopName();
      if (init_(max_contacts, TOUCH_FEEDBACK_DEFAULT) == FALSE) {
        TouchLog("InitializeTouchInjection failed err=" + std::to_string(::GetLastError()));
        return false;
      }
      return true;
    }

    bool Inject(const std::vector<TouchInjectContact>& contacts) override {
      if (!inject_ || contacts.empty() || contacts.size() > kMaxTouchContacts) return false;
      std::vector<POINTER_TOUCH_INFO> native(contacts.size());
      for (size_t i = 0; i < contacts.size(); ++i) {
        const auto& src = contacts[i];
        auto& dst = native[i];
        dst.pointerInfo.pointerType = PT_TOUCH;
        dst.pointerInfo.pointerId = src.id;
        dst.pointerInfo.pointerFlags = src.flags;
        dst.pointerInfo.ptPixelLocation.x = src.x;
        dst.pointerInfo.ptPixelLocation.y = src.y;
        dst.touchFlags = TOUCH_FLAG_NONE;
        dst.touchMask = TOUCH_MASK_CONTACTAREA | TOUCH_MASK_ORIENTATION | TOUCH_MASK_PRESSURE;
        dst.orientation = 90;
        dst.pressure = (src.flags & kTouchFlagInContact) != 0 ? 512u : 0u;
        dst.rcContact.left = src.contact_rect.left;
        dst.rcContact.top = src.contact_rect.top;
        dst.rcContact.right = src.contact_rect.right;
        dst.rcContact.bottom = src.contact_rect.bottom;
      }
      if (inject_(static_cast<UINT32>(native.size()), native.data()) == FALSE) {
        TouchLog("InjectTouchInput failed count=" + std::to_string(native.size()) +
                 " err=" + std::to_string(::GetLastError()));
        return false;
      }
      return true;
    }

   private:
    static void TouchLog(const std::string& line) {
      wchar_t flag[4] = {};
      if (::GetEnvironmentVariableW(L"OPENREMOTE_REMOTE_LOG", flag, 4) == 0) return;
      wchar_t dir[MAX_PATH] = {};
      ::GetTempPathW(MAX_PATH, dir);
      if (FILE* log = _wfsopen((std::wstring(dir) + L"openremote_remote.log").c_str(), L"a", _SH_DENYNO)) {
        SYSTEMTIME st{};
        ::GetLocalTime(&st);
        std::fprintf(log, "%02u:%02u:%02u.%03u [touch] %s\n", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds,
                     line.c_str());
        std::fclose(log);
      }
    }

    static void Resolve(InitFn* init, InjectFn* inject) {
      HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
      if (!user32) user32 = ::LoadLibraryW(L"user32.dll");
      if (!user32) return;
      *init = reinterpret_cast<InitFn>(::GetProcAddress(user32, "InitializeTouchInjection"));
      *inject = reinterpret_cast<InjectFn>(::GetProcAddress(user32, "InjectTouchInput"));
    }

    static std::wstring CurrentDesktopName() {
      HDESK desk = ::GetThreadDesktop(::GetCurrentThreadId());
      if (!desk) return {};
      wchar_t name[128] = {};
      DWORD needed = 0;
      if (!::GetUserObjectInformationW(desk, UOI_NAME, name, sizeof(name), &needed)) return {};
      return std::wstring(name);
    }

    InitFn init_ = nullptr;
    InjectFn inject_ = nullptr;
    std::wstring desktop_name_;
  };

  Win32Backend backend_;
  TouchStateMachine machine_;
};
#endif

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_TOUCH_H_
