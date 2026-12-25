#if os(macOS)
  import Foundation
  import Security

  enum IMEPermissions: Sendable, Equatable {
    case unavailable, invalidSignature, unsandboxed
    case sandboxed(client: Bool, server: Bool)

    static func inspect(_ url: URL) -> Self {
      var code: SecStaticCode?
      guard Bundle(url: url)?.executableURL?.lastPathComponent == "GenmaiIME",
        SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code
      else { return .unavailable }
      guard SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess else { return .invalidSignature }
      var info: CFDictionary?
      guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
        let values = info as? [String: Any],
        values[kSecCodeInfoIdentifier as String] as? String == "io.github.subdiox.genmai.inputmethod.Japanese"
      else { return .unavailable }
      let key = kSecCodeInfoEntitlementsDict as String
      guard values[key] != nil else { return .unsandboxed }
      guard let rights = values[key] as? [String: Any] else { return .unavailable }
      return evaluate(rights)
    }

    static func evaluate(_ rights: [String: Any]) -> Self {
      guard rights["com.apple.security.app-sandbox"] as? Bool == true else { return .unsandboxed }
      let client = rights["com.apple.security.network.client"] ?? false
      let server = rights["com.apple.security.network.server"] ?? false
      guard let client = client as? Bool, let server = server as? Bool else { return .unavailable }
      return .sandboxed(client: client, server: server)
    }
  }
#endif
