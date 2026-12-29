// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_SERVICE_H_
#define OPENREMOTE_NATIVE_REMOTE_SERVICE_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <string>
#include <thread>

#include "remote_desk_shadow.h"
#include "remote_service_policy.h"

#pragma comment(lib, "advapi32.lib")

namespace openremote_native::service_pipe {

inline Issue ServicePID(DWORD& pid) {
  pid = 0;
  SC_HANDLE scm = ::OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
  if (!scm) return Issue::Transport;
  SC_HANDLE service = ::OpenServiceW(scm, L"OpenRemote", SERVICE_QUERY_STATUS);
  const DWORD error = ::GetLastError();
  ::CloseServiceHandle(scm);
  if (!service) return error == ERROR_SERVICE_DOES_NOT_EXIST ? Issue::Absent : Issue::Transport;
  SERVICE_STATUS_PROCESS status{};
  DWORD needed = 0;
  const BOOL ok = ::QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO, reinterpret_cast<BYTE*>(&status),
                                         sizeof(status), &needed);
  ::CloseServiceHandle(service);
  if (!ok) return Issue::Transport;
  if (status.dwCurrentState == SERVICE_START_PENDING) return Issue::NotReady;
  if (status.dwCurrentState != SERVICE_RUNNING) return Issue::Absent;
  pid = status.dwProcessId;
  return pid ? Issue::None : Issue::NotReady;
}

inline DWORD RunningPID() {
  DWORD pid;
  ServicePID(pid);
  return pid;
}

inline const wchar_t* NoticeText(Issue issue, bool chinese) {
  switch (issue) {
    case Issue::NotReady:
      return chinese ? L"系统助手暂未就绪。请稍后重新连接；如果仍未就绪，请在「设置 → 安全」检查助手状态。"
                     : L"The system helper is not ready. Reconnect shortly. If this continues, check Settings > Security.";
    case Issue::Version:
      return chinese ? L"应用与系统助手的通信版本不兼容。请使用同一版本的安装程序更新两者。"
                     : L"The app and system helper use incompatible protocols. Update both with the same installer.";
    case Issue::Caller:
      return chinese ? L"系统助手未能确认当前登录身份，已拒绝请求。请用当前 Windows 桌面账号正常重开应用。"
                     : L"The helper could not verify the current sign-in and rejected the request. Reopen the app as the current desktop user.";
    case Issue::Peer:
      return chinese ? L"连接的进程与预期的系统助手不符，已停止连接。请在「设置 → 安全」检查系统助手。"
                     : L"The connected process does not match the expected helper. Connection stopped. Check Settings > Security.";
    case Issue::Rejected:
      return chinese ? L"系统助手未能完成请求。请确认当前远控会话和操作权限，必要时重新连接。"
                     : L"The system helper could not complete the request. Check the session and its permissions, then reconnect if needed.";
    case Issue::DisplayNotReady:
      return chinese ? L"虚拟屏驱动尚未就绪，请在被控端重新检测。"
                     : L"Recheck the virtual display driver on the host.";
    case Issue::DisplayChange:
      return chinese ? L"Windows 未能切换虚拟屏，请在被控端检查驱动状态。"
                     : L"Windows could not switch the virtual display. Check the driver on the host.";
    case Issue::Desktop:
      return chinese ? L"桌面助手未能建立连接。请稍后重新连接；如果仍然失败，请检查系统助手状态。"
                     : L"The desktop helper did not connect. Reconnect shortly. If this continues, check the system helper status.";
    default:
      return chinese ? L"与系统助手通信失败。请先确认操作是否已生效，再检查「设置 → 安全」中的系统助手状态。"
                     : L"Communication with the system helper failed. Check whether the action took effect, then check Settings > Security.";
  }
}

inline void Warn(Issue issue, bool cleanup = false) {
  static Notices notices;
  if (!notices.Begin(issue, cleanup)) return;
  std::thread([issue] {
    const bool chinese = PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE;
    ::MessageBoxW(nullptr, NoticeText(issue, chinese), L"OpenRemote", MB_OK | MB_ICONWARNING);
    notices.End();
  }).detach();
}

// Keep the operation and its buffers alive until cancellation has drained.
inline bool Transfer(HANDLE pipe, void* data, DWORD size, bool write, ULONGLONG deadline, DWORD& done) {
  OVERLAPPED op{};
  op.hEvent = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!op.hEvent) return false;
  BOOL ok = write ? ::WriteFile(pipe, data, size, nullptr, &op) : ::ReadFile(pipe, data, size, nullptr, &op);
  if (!ok && ::GetLastError() == ERROR_IO_PENDING) {
    const auto now = ::GetTickCount64();
    const auto wait = now < deadline ? static_cast<DWORD>(deadline - now) : 0u;
    if (::WaitForSingleObject(op.hEvent, wait) != WAIT_OBJECT_0) ::CancelIoEx(pipe, &op);
    // Completion may have won the race with CancelIoEx.
    ok = TRUE;
  }
  if (ok) ok = ::GetOverlappedResult(pipe, &op, &done, TRUE);
  ::CloseHandle(op.hEvent);
  return ok && done != 0;
}

// Never send legacy top-level commands, even when an old service is running.
// FILE_GENERIC_WRITE would permit creating additional pipe instances.
inline std::string Call(const std::string& operation, const DeskObservation* observation = nullptr,
                        bool cleanup = false, std::string_view lease = {}, Issue* failure = nullptr) {
  auto request = ServiceRequest(operation, observation, lease);
  if (request.empty()) {
    DWORD pid;
    const auto status = ServicePID(pid);
    Warn(status == Issue::None ? Issue::Rejected : status, cleanup);
    return {};
  }
  constexpr auto name = L"\\\\.\\pipe\\openremote-service-v2";
  HANDLE pipe = INVALID_HANDLE_VALUE;
  auto open = [&] {
    DWORD pid;
    const auto status = ServicePID(pid);
    if (status != Issue::None) return status;
    pipe = ::CreateFileW(name, FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE, 0, nullptr,
                         OPEN_EXISTING, FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS, nullptr);
    if (pipe == INVALID_HANDLE_VALUE) {
      const auto err = ::GetLastError();
      return err == ERROR_PIPE_BUSY || err == ERROR_FILE_NOT_FOUND ? Issue::NotReady : Issue::Transport;
    }
    ULONG server = 0;
    if (!::GetNamedPipeServerProcessId(pipe, &server) || RunningPID() != pid) return Issue::Transport;
    return server == pid ? Issue::None : Issue::Peer;
  };
  std::string reply;
  auto exchange = [&] {
    DWORD wrote = 0;
    if (!Transfer(pipe, request.data(), static_cast<DWORD>(request.size()), true, ::GetTickCount64() + 2000, wrote) ||
        wrote != request.size()) return Issue::Transport;
    const auto deadline = ::GetTickCount64() + 10000;  // Service may wait 5 s for its desktop child.
    while (reply.size() < 4096 && ::GetTickCount64() < deadline) {
      char buffer[512];
      DWORD got = 0;
      if (!Transfer(pipe, buffer, sizeof(buffer), false, deadline, got)) return Issue::Transport;
      reply.append(buffer, got);
      if (reply.find('\n') != std::string::npos) return CheckReply(reply, lease.empty() ? 2 : 3);
    }
    return Issue::Transport;
  };
  const auto issue = TryCall(open, [](unsigned ms) { ::Sleep(ms); }, exchange);
  if (pipe != INVALID_HANDLE_VALUE) ::CloseHandle(pipe);
  if (issue == Issue::None) return reply;
  if (failure) *failure = issue;
  Warn(issue, cleanup);
  return {};
}

}  // namespace openremote_native::service_pipe
#endif
