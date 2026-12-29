// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CryptoKit
import Darwin
import Foundation
import Security

#if canImport(PairingIPC)
import PairingIPC
#endif

/// LAN only. Both ends authenticate the other executable, including its environment.
/// The app never asks for a seed from the daemon, even when the signer is unavailable.
@available(macOS 13.0, *)
enum PairingService {
  private static let queue = DispatchQueue(label: "org.openremote.pairing.requests", qos: .userInitiated)
  // Accessed only by perform() on the serial request queue. A transient
  // signing-information failure during login must not outlive the request.
  private static var verifiedIdentity: (String, String)?
  private static func signingIdentity() -> (String, String)? {
    if let verifiedIdentity { return verifiedIdentity }
    guard let id = Bundle.main.bundleIdentifier,
      id == "org.openremote.app" else { return nil }
    var code: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
      SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
      let chain = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
      let leaf = chain.first else { return nil }
    let fingerprint = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
      .map { String(format: "%02x", $0) }.joined()
    let label = id + ".pairing"
    let identity = (label, "identifier \"\(label)\" and certificate leaf = H\"\(fingerprint)\"")
    verifiedIdentity = identity
    return identity
  }

  static func handle(_ method: String, _ args: [String: Any], _ result: @escaping (Any?) -> Void) {
    queue.async {
      let value = perform(method, args)
      DispatchQueue.main.async { result(value) }
    }
  }

  private static func perform(_ method: String, _ args: [String: Any]) -> Any? {
    guard let (label, requirement) = signingIdentity(), let slot = args["slot"] as? String,
      UUID(uuidString: slot)?.uuidString.lowercased() == slot,
      let pin = args["pin"] as? String, pin.utf8.count == 64,
      pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }

    func request(_ action: String, data: Data? = nil) -> Data? {
      var object = ["action": action, "slot": slot, "pin": pin]
      if let data { object["data"] = data.base64EncodedString() }
      guard let body = try? JSONEncoder().encode(object) else { return nil }
      return ORPairingCall(label, requirement, body, action == "certificate")
    }

    switch method {
    case "pairingServiceCertificate":
      return request("certificate")?.base64EncodedString()
    case "pairingServiceSign":
      guard let str = args["data"] as? String, str.utf8.count <= 224,
        let input = Data(base64Encoded: str), let signature = request("sign", data: input),
        signature.count == 64 else { return nil }
      return signature.base64EncodedString()
    case "pairingServiceRestore":
      guard var seed = UnlockVault.pairingSeed(slot, managed: args["managed"] as? Bool == true) else { return false }
      defer { seed.resetBytes(in: 0..<seed.count) }
      guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return false }
      return key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined() == pin
    case "pairingServiceAdopt":
      // Called only on explicit enrollment. Keep the old item for rollback.
      guard let prompt = args["prompt"] as? String, !prompt.isEmpty else { return false }
      if request("certificate") != nil { return true }
      if !FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/\(label).plist") {
        guard let path = Bundle.main.url(forAuxiliaryExecutable: "openremote-pairing")?.path,
          (try? AWDLHelper.authorize(installScript(label, requirement, path), prompt: prompt)) == true
          else { return false }
      }
      guard var seed = UnlockVault.pairingSeed(slot, managed: args["managed"] as? Bool == true) else { return false }
      defer { seed.resetBytes(in: 0..<seed.count) }
      guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
        key.publicKey.rawRepresentation.map({ String(format: "%02x", $0) }).joined() == pin,
        request("adopt", data: seed) == key.publicKey.rawRepresentation,
        request("certificate") != nil else { return false }
      return true
    default: return nil
    }
  }

  // The installer checks the actual root-owned staging file before publication.
  // Only the signed helper and fixed plist go through it. No credentials in argv.
  static func installScript(_ label: String, _ requirement: String, _ source: String) -> String {
    let quoted = source.replacingOccurrences(of: "'", with: "'\\''")
    let tool = "/Library/PrivilegedHelperTools/\(label)"
    let plist = "/Library/LaunchDaemons/\(label).plist"
    return """
      set -eu
      umask 077
      test ! -L /Library/PrivilegedHelperTools
      test ! -L /Library/LaunchDaemons
      /bin/mkdir -p -m 755 /Library/PrivilegedHelperTools
      test ! -e '\(tool)' && test ! -e '\(plist)' || exit 1
      bin=$(/usr/bin/mktemp '\(tool).XXXXXXXX')
      config=''
      trap '/bin/rm -f "$bin" "${config:-$bin}"' EXIT
      config=$(/usr/bin/mktemp '\(plist).XXXXXXXX')
      /bin/cat < '\(quoted)' > "$bin"
      /usr/bin/codesign --verify --strict --test-requirement='=\(requirement)' "$bin"
      /bin/cat > "$config" <<'PLIST'
      <?xml version="1.0" encoding="UTF-8"?>
      <plist version="1.0"><dict>
      <key>Label</key><string>\(label)</string>
      <key>ProgramArguments</key><array><string>\(tool)</string></array>
      <key>MachServices</key><dict><key>\(label)</key><true/></dict>
      </dict></plist>
      PLIST
      /usr/bin/plutil -lint "$config"
      /usr/sbin/chown root:wheel "$bin" "$config"
      /bin/chmod 755 "$bin"
      /bin/chmod 644 "$config"
      /bin/ln "$bin" '\(tool)'
      if ! /bin/ln "$config" '\(plist)'; then /bin/rm -f '\(tool)'; exit 1; fi
      if ! /bin/launchctl bootstrap system '\(plist)'; then
        /bin/rm -f '\(plist)' '\(tool)'
        exit 1
      fi
      """
  }
}
