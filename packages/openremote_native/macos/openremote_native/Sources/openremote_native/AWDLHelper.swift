// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Darwin
import Foundation

enum AWDLHelper {
  static let label = "org.openremote.app.awdl"
  static let executable = "/Library/PrivilegedHelperTools/\(label)"
  static let plistPath = "/Library/LaunchDaemons/\(label).plist"
  static let socketPath = "/var/run/\(label).sock"
  static let version = 1
  private static let greeting = "openremote-awdl "
  private static let lockPath = "/Library/LaunchDaemons/.\(label).lock"

  enum Installation: String { case missing, ready, update, inactive }
  enum Failure: Error { case unavailable, protocolError, denied, adminFailed }

  static var installation: Installation {
    let hasPlist = trustedFile(plistPath, type: S_IFREG)
    let hasExecutable = trustedFile(executable, type: S_IFREG)
    if !hasPlist && !hasExecutable { return .missing }
    guard hasPlist, hasExecutable, let bytes = try? Data(contentsOf: URL(fileURLWithPath: executable)),
      let installed = embeddedVersion(bytes), installed >= version else { return .update }
    return socketAvailable ? .ready : .inactive
  }

  static var socketAvailable: Bool { trustedFile(socketPath, type: S_IFSOCK) }

  private static func trustedFile(_ path: String, type: mode_t) -> Bool {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_uid == 0,
      info.st_mode & S_IFMT == type else { return false }
    return type == S_IFSOCK || info.st_mode & 0o022 == 0
  }

  static func embeddedVersion(_ bytes: Data) -> Int? {
    guard let start = bytes.range(of: Data(greeting.utf8))?.upperBound,
      let end = bytes[start...].prefix(11).firstIndex(of: 10) else { return nil }
    return parseVersion(greeting + String(decoding: bytes[start..<end], as: UTF8.self))
  }

  private static func parseVersion(_ line: String) -> Int? {
    guard line.hasPrefix(greeting) else { return nil }
    let digits = line.dropFirst(greeting.count)
    guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return Int(digits)
  }

  final class Lease {
    private let fd: Int32

    init(path: String = AWDLHelper.socketPath, expectedUID: uid_t = 0) throws {
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw Failure.unavailable }
      do {
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
          setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
          setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw Failure.unavailable }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
          throw Failure.unavailable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes.map(UInt8.init(bitPattern:))) }
        let connected = withUnsafePointer(to: &address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
          }
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard connected == 0, getpeereid(fd, &uid, &gid) == 0, uid == expectedUID else {
          throw Failure.unavailable
        }
        guard let version = parseVersion(try Self.readLine(fd)), version >= AWDLHelper.version else {
          throw Failure.protocolError
        }
        let request = Array("hold\n".utf8)
        guard request.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == request.count,
          try Self.readLine(fd) == "ok" else { throw Failure.denied }
      } catch {
        close(fd)
        throw error
      }
      self.fd = fd
    }

    var alive: Bool {
      var byte: UInt8 = 0
      let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
      return count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR))
    }

    deinit { close(fd) }

    private static func readLine(_ fd: Int32) throws -> String {
      var line: [UInt8] = []
      let deadline = ProcessInfo.processInfo.systemUptime + 3
      while line.count < 64 {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        let milliseconds = Int32(max(0, ceil(remaining * 1000)))
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard remaining > 0, poll(&descriptor, 1, milliseconds) > 0 else { break }
        var byte: UInt8 = 0
        guard read(fd, &byte, 1) == 1 else { break }
        if byte == 10 { return String(decoding: line, as: UTF8.self) }
        line.append(byte)
      }
      throw Failure.protocolError
    }
  }

  static let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>\(label)</string>
      <key>ProgramArguments</key><array><string>\(executable)</string></array>
      <key>AssociatedBundleIdentifiers</key><array><string>org.openremote.app</string></array>
      <key>Sockets</key><dict><key>Listeners</key><dict>
        <key>SockPathName</key><string>\(socketPath)</string>
        <key>SockPathMode</key><integer>438</integer>
      </dict></dict>
    </dict>
    </plist>
    """

  private static let bootout = """
    if /bin/launchctl print system/\(label) >/dev/null 2>&1; then
      /bin/launchctl bootout system/\(label)
    fi
    """

  private static func locked(_ script: String) -> String {
    let quotedScript = script.replacingOccurrences(of: "'", with: "'\\''")
    return "umask 022\nexec /usr/bin/lockf -t 5 \(lockPath) /bin/sh -ec '\(quotedScript)'\n"
  }

  static func installScript(_ binary: Data) -> String {
    let encoded = binary.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
    return locked("""
      /bin/mkdir -p -m 755 /Library/PrivilegedHelperTools
      new=$(/usr/bin/mktemp /Library/PrivilegedHelperTools/.\(label).XXXXXXXX)
      config=''
      trap '/bin/rm -f "$new" "${config:-$new}"' EXIT
      trap 'exit 1' HUP INT TERM
      config=$(/usr/bin/mktemp /Library/LaunchDaemons/.\(label).XXXXXXXX)
      /usr/bin/base64 -D -o "$new" <<'OPENREMOTE_AWDL_BINARY'
      \(encoded)
      OPENREMOTE_AWDL_BINARY
      /bin/cat > "$config" <<'OPENREMOTE_AWDL_PLIST'
      \(plist)
      OPENREMOTE_AWDL_PLIST
      /usr/bin/plutil -lint "$config"
      /usr/sbin/chown root:wheel "$new" "$config"
      /bin/chmod 755 "$new"
      /bin/chmod 644 "$config"
      \(bootout)
      /bin/mv -f "$new" \(executable)
      /bin/mv -f "$config" \(plistPath)
      if /bin/launchctl print-disabled system | /usr/bin/grep -q '"\(label)" => disabled'; then
        /bin/launchctl enable system/\(label)
      fi
      /bin/launchctl bootstrap system \(plistPath)
      """)
  }

  static var uninstallScript: String {
    locked("""
      \(bootout)
      /bin/rm -f \(plistPath) \(executable) \(socketPath)
      """)
  }

  /// The payload passes directly to the authorization process via argv.
  /// Privileged file writes only use temporary files created in root-owned directories.
  static func install(prompt: String) throws -> Bool {
    guard let url = Bundle.main.url(forAuxiliaryExecutable: label),
      let binary = try? Data(contentsOf: url), embeddedVersion(binary) == version else { throw Failure.unavailable }
    return try authorize(installScript(binary), prompt: prompt)
  }

  static func uninstall(prompt: String) throws -> Bool { try authorize(uninstallScript, prompt: prompt) }

  static func authorize(_ script: String, prompt: String) throws -> Bool {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", "on run argv", "-e",
      "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
      "-e", "end run", "--", script, prompt]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    try process.run()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    if process.terminationStatus == 0 { return true }
    if message.contains("(-128)") { return false }
    NSLog("AWDL helper authorization failed: %@", message)
    throw Failure.adminFailed
  }
}
