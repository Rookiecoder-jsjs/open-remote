// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation
import LocalAuthentication
import Security

/// The local signing identity uses the macOS login keychain. A fresh Touch
/// ID evaluation gates access to entries in the biometric service.
enum UnlockVault {
  static func handle(_ method: String, _ args: [String: Any], _ reply: @escaping (Any?) -> Void) {
    if method == "unlockVaultBiometrics" {
      reply(LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil))
      return
    }
    guard let slot = args["slot"] as? String, UUID(uuidString: slot) != nil else {
      reply(false)
      return
    }
    let verify = args["verify"] as? Bool == true
    let prompt = args["prompt"] as? String ?? "Unlock remote device"
    let secret = args["secret"] as? String
    let pairing = !verify && args["purpose"] as? String == "lan"
    func finish(_ value: Any?) { DispatchQueue.main.async { reply(value) } }

    DispatchQueue.global(qos: .userInitiated).async {
      if verify && method != "unlockVaultDelete" {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: prompt) { authorized, _ in
          guard authorized, let domain = biometricDomain(context) else {
            finish(method == "unlockVaultRead" ? nil : false)
            return
          }
          finish(perform(method, slot: slot, verify: true, domain: domain, secret: secret))
        }
      } else {
        finish(perform(method, slot: slot, verify: verify, domain: Data(), secret: secret, pairing: pairing))
      }
    }
  }

  private static func biometricDomain(_ context: LAContext) -> Data? {
    if #available(macOS 15.0, *) { return context.domainState.biometry.stateHash }
    return context.evaluatedPolicyDomainState
  }

  static func pairingSeed(_ slot: String, managed: Bool) -> Data? {
    guard UUID(uuidString: slot) != nil,
      let value = perform("unlockVaultRead", slot: slot, verify: false, domain: Data(), secret: nil, pairing: managed) as? String,
      value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { return nil }
    var bytes = Data()
    for index in stride(from: 0, to: 64, by: 2) {
      guard let byte = UInt8(value.dropFirst(index).prefix(2), radix: 16) else { return nil }
      bytes.append(byte)
    }
    return bytes
  }

  private struct Item: Codable {
    let secret: String
    let domain: Data
  }

  private static func perform(_ method: String, slot: String, verify: Bool, domain: Data, secret: String?, pairing: Bool = false) -> Any? {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: pairing ? "OpenRemote.LocalPairing" :
        (verify ? "OpenRemote.SessionUnlock.Verified" : "OpenRemote.SessionUnlock"),
      kSecAttrAccount as String: slot,
      kSecAttrSynchronizable as String: false,
    ]
    switch method {
    case "unlockVaultWrite":
      guard let secret, !secret.isEmpty, secret.utf8.count <= 384,
            let data = try? JSONEncoder().encode(Item(secret: secret, domain: domain)) else { return false }
      query[kSecValueData as String] = data
      return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    case "unlockVaultRead":
      query[kSecReturnData as String] = true
      var value: CFTypeRef?
      guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
            let data = value as? Data,
            let item = try? JSONDecoder().decode(Item.self, from: data),
            item.domain == domain
      else { return nil }
      return item.secret
    case "unlockVaultDelete":
      let status = SecItemDelete(query as CFDictionary)
      return status == errSecSuccess || status == errSecItemNotFound
    default:
      return false
    }
  }
}
