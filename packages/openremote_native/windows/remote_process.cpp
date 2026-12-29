// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_channel_internal.h"
#include "remote_audio.h"
#include "remote_clipboard.h"
#include "virtual_gamepad.h"

#include <objbase.h>
#include <share.h>

#include <algorithm>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <sstream>
#include <thread>
#include <utility>
#include <vector>

#include "remote_json.h"
#include "../main_thread_watchdog.h"

namespace openremote_native {
namespace channel_internal {

using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// MARK: - Platform thread

constexpr UINT kRunTasks = WM_APP + 0x3A;
HWND g_dispatch = nullptr;
std::mutex g_tasks_mutex;
std::deque<std::function<void()>> g_tasks;

LRESULT CALLBACK DispatchProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kRunTasks) {
    std::deque<std::function<void()>> tasks;
    {
      std::lock_guard<std::mutex> lock(g_tasks_mutex);
      tasks.swap(g_tasks);
    }
    for (auto& task : tasks) task();
    return 0;
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

// No proxy (the server is usually on the LAN) and no server secrets.
std::vector<wchar_t> HelperEnvironment() {
  static const wchar_t* kDropped[] = {L"OPENREMOTE_LOG_DIR", L"GOTRACEBACK",
                                      L"http_proxy", L"https_proxy", L"all_proxy"};
  std::vector<wchar_t> block;
  wchar_t* strings = ::GetEnvironmentStringsW();
  if (!strings) return block;
  for (const wchar_t* p = strings; *p; p += wcslen(p) + 1) {
    const std::wstring entry(p);
    const size_t eq = entry.find(L'=', 1);
    const std::wstring name = eq == std::wstring::npos ? entry : entry.substr(0, eq);
    bool drop = false;
    for (const wchar_t* d : kDropped) drop = drop || _wcsicmp(name.c_str(), d) == 0;
    for (const wchar_t* suffix : {L"_HOST_KEY", L"_TURN_SECRET"}) {
      const size_t size = wcslen(suffix);
      if (name.size() >= size && _wcsicmp(name.c_str() + (name.size() - size), suffix) == 0) drop = true;
    }
    if (drop) continue;
    block.insert(block.end(), entry.begin(), entry.end());
    block.push_back(L'\0');
  }
  ::FreeEnvironmentStringsW(strings);
  for (const auto& item : {std::wstring(L"GOTRACEBACK=all"),
                           L"OPENREMOTE_LOG_DIR=" + or_log::Directory().wstring()}) {
    block.insert(block.end(), item.begin(), item.end());
    block.push_back(0);
  }
  block.push_back(L'\0');
  return block;
}

// Helpers die with the app.
HANDLE Job() {
  static HANDLE job = [] {
    HANDLE h = ::CreateJobObjectW(nullptr, nullptr);
    if (h) {
      JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
      info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
      ::SetInformationJobObject(h, JobObjectExtendedLimitInformation, &info, sizeof(info));
    }
    return h;
  }();
  return job;
}

}  // namespace

void InitMainThread() {
  if (g_dispatch) return;
  WNDCLASSW wc{};
  wc.lpfnWndProc = DispatchProc;
  wc.hInstance = ::GetModuleHandleW(nullptr);
  wc.lpszClassName = L"OpenRemoteDispatch";
  ::RegisterClassW(&wc);
  g_dispatch = ::CreateWindowExW(0, wc.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, wc.hInstance, nullptr);
  if (g_dispatch) {
    or_log::Start([] {
      OnMain([] {
        or_log::acknowledged.store(or_log::Millis());
        or_log::pending.store(false);
      });
    });
  }
}

HWND ClipboardOwner() { return g_dispatch; }

void OnMain(std::function<void()> task) {
  {
    std::lock_guard<std::mutex> lock(g_tasks_mutex);
    g_tasks.push_back(std::move(task));
  }
  if (g_dispatch) ::PostMessageW(g_dispatch, kRunTasks, 0, 0);
}

std::wstring Wide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  const int n = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring out(n, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(), n);
  return out;
}

std::string Utf8(const std::wstring& wide) {
  if (wide.empty()) return "";
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
  std::string out(n, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), out.data(), n, nullptr, nullptr);
  return out;
}

std::string NewId() {
  GUID guid{};
  ::CoCreateGuid(&guid);
  wchar_t text[64] = {};
  ::StringFromGUID2(guid, text, 64);
  std::string id = Utf8(text);
  id.erase(std::remove(id.begin(), id.end(), '{'), id.end());
  id.erase(std::remove(id.begin(), id.end(), '}'), id.end());
  return id;
}

// MARK: - Helper process

std::wstring HelperPath() {
  wchar_t env[MAX_PATH] = {};
  if (::GetEnvironmentVariableW(L"OPENREMOTE_HELPER", env, MAX_PATH) > 0 &&
      ::GetFileAttributesW(env) != INVALID_FILE_ATTRIBUTES) {
    return env;
  }
  wchar_t path[MAX_PATH] = {};
  ::GetModuleFileNameW(nullptr, path, MAX_PATH);
  std::wstring dir(path);
  const size_t slash = dir.find_last_of(L"\\/");
  dir = slash == std::wstring::npos ? L"" : dir.substr(0, slash + 1);
  const std::wstring helper = dir + L"open-remote.exe";
  return ::GetFileAttributesW(helper.c_str()) != INVALID_FILE_ATTRIBUTES ? helper : L"";
}

std::wstring CodecsArgument(bool hevc, bool av1) {
  std::wstring codecs;
  if (av1) codecs += L"av1,";
  if (hevc) codecs += L"h265,";
  return codecs + L"h264";
}

bool Spawn(const std::wstring& arguments, Process* out) {
  const std::wstring helper = HelperPath();
  if (helper.empty()) return false;
  SECURITY_ATTRIBUTES inherit{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
  HANDLE in_read = nullptr, in_write = nullptr, out_read = nullptr, out_write = nullptr;
  if (!::CreatePipe(&in_read, &in_write, &inherit, 1 << 20)) return false;
  if (!::CreatePipe(&out_read, &out_write, &inherit, 1 << 20)) {
    ::CloseHandle(in_read);
    ::CloseHandle(in_write);
    return false;
  }
  ::SetHandleInformation(in_write, HANDLE_FLAG_INHERIT, 0);
  ::SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0);
  const std::string role = arguments.rfind(L"viewer ", 0) == 0 ? "viewer" :
                           arguments.rfind(L"agent ", 0) == 0 ? "agent" : "service";
  const auto path = or_log::Rotate("helper-" + role + "-" + or_log::Timestamp(true) + ".stderr.log", 2 << 20);
  HANDLE stderr_file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA,
      FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (stderr_file == INVALID_HANDLE_VALUE) {
    stderr_file = ::CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                &inherit, OPEN_EXISTING, 0, nullptr);
  }
  // Only these three handles reach the child.
  HANDLE inherited[3] = {in_read, out_write, stderr_file};
  SIZE_T size = 0;
  ::InitializeProcThreadAttributeList(nullptr, 1, 0, &size);
  std::vector<uint8_t> storage(size);
  auto* attributes = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
  ::InitializeProcThreadAttributeList(attributes, 1, 0, &size);
  ::UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherited,
                              stderr_file == INVALID_HANDLE_VALUE ? 2 * sizeof(HANDLE) : 3 * sizeof(HANDLE),
                              nullptr, nullptr);
  STARTUPINFOEXW startup{};
  startup.StartupInfo.cb = sizeof(startup);
  startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  startup.StartupInfo.hStdInput = in_read;
  startup.StartupInfo.hStdOutput = out_write;
  startup.StartupInfo.hStdError = stderr_file == INVALID_HANDLE_VALUE ? out_write : stderr_file;
  startup.lpAttributeList = attributes;
  std::wstring command = L"\"" + helper + L"\" " + arguments;
  auto environment = HelperEnvironment();
  PROCESS_INFORMATION info{};
  const BOOL ok = ::CreateProcessW(helper.c_str(), command.data(), nullptr, nullptr, TRUE,
                                   CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
                                   environment.empty() ? nullptr : environment.data(), nullptr,
                                   &startup.StartupInfo, &info);
  ::DeleteProcThreadAttributeList(attributes);
  ::CloseHandle(in_read);
  ::CloseHandle(out_write);
  if (stderr_file != INVALID_HANDLE_VALUE) ::CloseHandle(stderr_file);
  if (!ok) {
    ::CloseHandle(in_write);
    ::CloseHandle(out_read);
    return false;
  }
  if (HANDLE job = Job()) ::AssignProcessToJobObject(job, info.hProcess);
  ::CloseHandle(info.hThread);
  out->process = info.hProcess;
  out->input = in_write;
  out->output = out_read;
  return true;
}

bool ReadExactly(HANDLE pipe, uint8_t* data, size_t count) {
  size_t done = 0;
  while (done < count) {
    DWORD got = 0;
    if (!::ReadFile(pipe, data + done, static_cast<DWORD>((std::min)(count - done, size_t{1} << 20)), &got,
                    nullptr) ||
        got == 0) {
      return false;
    }
    done += got;
  }
  return true;
}

namespace {
struct CableWaiter {
  std::function<void(const char*)> done;
  std::function<void()> installing;
};
// Owned by the platform thread. Local and remote requests share one UAC prompt.
std::vector<CableWaiter> cable_waiters;
std::string cable_progress;

void CableProgress(const std::string& progress) {
  cable_progress = progress;
  if (progress == "install") {
    for (auto& waiter : cable_waiters) {
      if (waiter.installing) {
        auto callback = std::move(waiter.installing);
        waiter.installing = {};
        callback();
      }
    }
  }
}

const char* CableError(DWORD code) {
  switch (code) {  // See internal/winsvc/components.go.
    case 11: return "mic-setup-cancelled";
    case 12: return "mic-access-denied";
    case 14: return "windows-virtual-device-restart-required";
    case 15: return "mic-unsupported-arch";
    case 30: return "mic-download-timeout";
    case 31: return "mic-download-network";
    case 32: return "mic-download-tls";
    case 33: return "mic-download-http";
    case 34: return "mic-package-invalid";
    case 35: return "mic-extract-failed";
    case 36: return "mic-setup-failed";
    case 37: return "mic-local-file";
    case 38: return "mic-download-proxy";
    default: return "virtual-device-install-failed";
  }
}

void ReadCableProgress(HANDLE pipe) {
  char buf[512];
  std::string pending;
  DWORD n = 0;
  while (::ReadFile(pipe, buf, sizeof(buf), &n, nullptr) && n) {
    pending.append(buf, n);
    size_t end = 0;
    while ((end = pending.find('\n')) != std::string::npos) {
      std::istringstream line(pending.substr(0, end));
      pending.erase(0, end + 1);
      std::string stage;
      unsigned received, total;
      if (!(line >> stage >> received >> total)) continue;
      if (stage == "download") stage += " " + std::to_string(received) + " " + std::to_string(total);
      else if (stage != "verified" && stage != "install") continue;
      OnMain([stage] { CableProgress(stage); });
    }
    if (pending.size() > sizeof(buf)) pending.clear();
  }
  ::CloseHandle(pipe);
}
}  // namespace

std::string MicrophoneInstallProgress() { return cable_progress; }

void InstallVirtualMicrophone(std::function<void(const char*)> completion, std::wstring zip,
                              std::function<void()> on_install, bool repair) {
  if (!zip.empty() && (zip.find_first_of(L"\"\r\n") != zip.npos || zip.back() == L'\\')) {
    return completion("mic-local-file");
  }
  if (cable_waiters.empty()) {
    const char* issue = VirtualMicrophoneIssue();
    if (!issue || (strcmp(issue, "windows-virtual-device-missing") != 0 &&
                   !(repair && strcmp(issue, "mic-cable-partial") == 0))) return completion(issue);
  } else if (!zip.empty()) {
    return completion("mic-setup-busy");
  }
  if (!cable_waiters.empty() && on_install && (cable_progress == "install" || cable_progress == "detect")) {
    on_install();
    on_install = {};
  }
  cable_waiters.push_back({std::move(completion), std::move(on_install)});
  if (cable_waiters.size() != 1) return;
  const auto finish = [](const char* error) {
    cable_progress.clear();
    std::vector<CableWaiter> callbacks;
    callbacks.swap(cable_waiters);
    for (const auto& waiter : callbacks) waiter.done(error);
  };
  Process child;
  std::wstring command = L"service microphone-install";
  if (!zip.empty()) command += L" \"" + zip + L"\"";
  CableProgress(zip.empty() ? "download 0 0" : "verify");
  if (!Spawn(command, &child)) return finish("virtual-device-install-failed");
  ::CloseHandle(child.input);
  std::thread([child, finish] {
    ReadCableProgress(child.output);
    DWORD code = 1;
    if (::WaitForSingleObject(child.process, INFINITE) == WAIT_OBJECT_0) ::GetExitCodeProcess(child.process, &code);
    ::CloseHandle(child.process);
    const char* error = CableError(code);
    if (code == 0) {
      OnMain([] { CableProgress("detect"); });
      for (int attempt = 0; attempt < 24; ++attempt) {
        error = VirtualMicrophoneIssue();
        if (!error || (strcmp(error, "windows-virtual-device-missing") != 0 &&
                       strcmp(error, "mic-cable-partial") != 0)) break;
        error = "windows-virtual-device-restart-required";
        ::Sleep(500);
      }
    }
    if (error && strcmp(error, "windows-virtual-device-restart-required") == 0) MarkCableRestart();
    OnMain([finish, error] { finish(error); });
  }).detach();
}

void InstallGamepadDriver(std::function<void(const char*)> completion) {
  std::thread([completion = std::move(completion)] {
    static std::mutex installing;
    std::lock_guard<std::mutex> lock(installing);
    if (HasGamepadDriver()) return completion(nullptr);
    Process child;
    if (!Spawn(L"service gamepad-install", &child)) return completion("gamepad-driver-install-failed");
    ::CloseHandle(child.input);
    ::CloseHandle(child.output);
    const auto result = ::WaitForSingleObject(child.process, INFINITE);
    DWORD exit = 1;
    ::GetExitCodeProcess(child.process, &exit);
    ::CloseHandle(child.process);
    if (result != WAIT_OBJECT_0 || exit != 0) return completion("gamepad-driver-install-failed");
    for (int attempt = 0; attempt < 16; ++attempt) {
      if (HasGamepadDriver()) return completion(nullptr);
      ::Sleep(500);
    }
    completion("gamepad-driver-restart-required");
  }).detach();
}

void TerminateLater(HANDLE process, DWORD ms) {
  HANDLE copy = nullptr;
  if (!::DuplicateHandle(::GetCurrentProcess(), process, ::GetCurrentProcess(), &copy, 0, FALSE,
                         DUPLICATE_SAME_ACCESS)) {
    return;
  }
  std::thread([copy, ms] {
    if (::WaitForSingleObject(copy, ms) == WAIT_TIMEOUT) ::TerminateProcess(copy, 1);
    ::CloseHandle(copy);
  }).detach();
}

struct PipeWriter::State {
  HANDLE pipe = nullptr;
  std::mutex mutex;
  std::condition_variable cv;
  std::deque<std::pair<std::string, bool>> queue;
  int video = 0;
  bool closing = false;
  bool failed = false;
};

PipeWriter::PipeWriter(HANDLE pipe) : state_(std::make_shared<State>()) {
  state_->pipe = pipe;
  auto state = state_;
  std::thread([state] { Run(state); }).detach();
}

PipeWriter::~PipeWriter() { Close(); }

// Keep one ordered queue, invalidating writers held by old capture callbacks.
std::shared_ptr<PipeWriter> PipeWriter::Successor() {
  std::lock_guard<std::mutex> lock(state_->mutex);
  retired_ = true;
  return std::shared_ptr<PipeWriter>(new PipeWriter(state_));
}

bool PipeWriter::Send(std::string bytes, bool video) {
  std::lock_guard<std::mutex> lock(state_->mutex);
  if (retired_ || state_->closing || state_->failed) return false;
  if (video && state_->video >= 2) return false;
  if (video) ++state_->video;
  state_->queue.push_back({std::move(bytes), video});
  state_->cv.notify_one();
  return true;
}

bool PipeWriter::Frame(uint8_t kind, const uint8_t* data, size_t size) {
  const size_t limit = kind == kClipboardRich ? remote_clipboard::kFrameLimit : kMaxFrame;
  if (size == 0 || size > limit) return false;
  std::string bytes(5 + size, '\0');
  bytes[0] = static_cast<char>(kind);
  bytes[1] = static_cast<char>((size >> 24) & 0xFF);
  bytes[2] = static_cast<char>((size >> 16) & 0xFF);
  bytes[3] = static_cast<char>((size >> 8) & 0xFF);
  bytes[4] = static_cast<char>(size & 0xFF);
  std::memcpy(bytes.data() + 5, data, size);
  return Send(std::move(bytes), kind == kVideo || kind == kVideoAV1 || kind == kVideoMultiScreen);
}

void PipeWriter::FrameJson(const EncodableMap& value) {
  const std::string text = json::Stringify(EncodableValue(value));
  Frame(kCommand, reinterpret_cast<const uint8_t*>(text.data()), text.size());
}

void PipeWriter::Line(const EncodableMap& value) { Send(json::Stringify(EncodableValue(value)) + "\n"); }

void PipeWriter::Close() {
  std::lock_guard<std::mutex> lock(state_->mutex);
  if (retired_) return;
  state_->closing = true;
  state_->cv.notify_one();
}

void PipeWriter::Run(std::shared_ptr<State> state) {
  while (true) {
    std::pair<std::string, bool> item;
    {
      std::unique_lock<std::mutex> lock(state->mutex);
      state->cv.wait(lock, [&] { return !state->queue.empty() || state->closing; });
      if (state->queue.empty()) break;
      item = std::move(state->queue.front());
      state->queue.pop_front();
    }
    size_t done = 0;
    bool ok = true;
    while (done < item.first.size()) {
      DWORD wrote = 0;
      if (!::WriteFile(state->pipe, item.first.data() + done, static_cast<DWORD>(item.first.size() - done), &wrote,
                       nullptr)) {
        ok = false;
        break;
      }
      done += wrote;
    }
    std::lock_guard<std::mutex> lock(state->mutex);
    if (item.second) --state->video;
    if (!ok) {
      state->failed = true;
      state->queue.clear();
      break;
    }
  }
  ::CloseHandle(state->pipe);
}

namespace {
const std::wstring& RemoteLogPath() {
  static const std::wstring path = [] {
    wchar_t flag[4] = {};
    if (::GetEnvironmentVariableW(L"OPENREMOTE_REMOTE_LOG", flag, 4) == 0) return std::wstring{};
    wchar_t dir[MAX_PATH] = {};
    ::GetTempPathW(MAX_PATH, dir);
    return std::wstring(dir) + L"openremote_remote.log";
  }();
  return path;
}
}  // namespace

void LogLine(const char* tag, const char* line) {
  const auto& path = RemoteLogPath();
  if (path.empty()) return;
  if (FILE* log = _wfsopen(path.c_str(), L"a", _SH_DENYNO)) {
    if (tag && tag[0]) std::fprintf(log, "[%s] %s\n", tag, line);
    else std::fprintf(log, "%s\n", line);
    std::fclose(log);
  }
}

void RemoteLog(const char* line) { LogLine("host", line); }

}  // namespace channel_internal
}  // namespace openremote_native
