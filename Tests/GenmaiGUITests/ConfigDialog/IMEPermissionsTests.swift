#if os(macOS)
  import Foundation
  import Testing

  @testable import GenmaiGUI

  @Suite struct IMEPermissionsTests {
    @Test func distinguishesNetworkRights() {
      var rights: [String: Any] = [:]
      #expect(IMEPermissions.evaluate(rights) == .unsandboxed)
      rights["com.apple.security.app-sandbox"] = true
      #expect(IMEPermissions.evaluate(rights) == .sandboxed(client: false, server: false))
      rights["com.apple.security.network.client"] = true
      #expect(IMEPermissions.evaluate(rights) == .sandboxed(client: true, server: false))
      rights["com.apple.security.network.server"] = true
      #expect(IMEPermissions.evaluate(rights) == .sandboxed(client: true, server: true))
      rights["com.apple.security.network.server"] = "unknown"
      #expect(IMEPermissions.evaluate(rights) == .unavailable)
    }

    @Test func missingBundle() {
      #expect(IMEPermissions.inspect(URL.temporaryDirectory.appending(path: UUID().uuidString)) == .unavailable)
    }
  }
#endif
