// Port of MacProcess::LaunchGenmaiTool / LaunchErrorMessageDialog (mozc/src/base/mac/mac_process.mm,
// 3.35.6354).
//
// The C++ launches ConfigDialog.app / DictionaryTool.app / ... (thin wrappers of GenmaiApp.app) from the
// server directory and passes the mode through environment variables. The Swift bundle ships a single
// Genmai app in Contents/Resources. AppLaunchRequest carries the mode across the sandbox boundary.

import AppKit
import GenmaiBase
import GenmaiClient

@MainActor
public final class MacAppLauncher: AppLauncher {
  private let toolURL: URL

  /// - Parameter toolURL: the Genmai app. Defaults to Contents/Resources/Genmai.app of the main bundle.
  public init(toolURL: URL? = nil) {
    self.toolURL =
      toolURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/" + GenmaiConst.kGenmaiApp)
  }

  private static var launching = false

  private func launch(_ request: AppLaunchRequest, background: Bool) async throws -> NSRunningApplication {
    while Self.launching { try await Task.sleep(for: .milliseconds(50)) }
    Self.launching = true
    defer { Self.launching = false }
    // Clean up interrupted launches, including failures before the tool starts.
    _ = AppLaunchRequest.take()
    try request.publish()
    defer { _ = AppLaunchRequest.take() }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = !background
    configuration.hides = background
    let app = try await NSWorkspace.shared.openApplication(at: toolURL, configuration: configuration)
    for _ in 0..<200 {
      if !AppLaunchRequest.pending { return app }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw CocoaError(.executableLoad)
  }

  func checkForUpdates() async throws {
    let app = try await launch(AppLaunchRequest(mode: GenmaiUpdateSettings.backgroundMode), background: true)
    for _ in 0..<120 {
      if app.isTerminated { return }
      try await Task.sleep(for: .seconds(1))
    }
  }

  @discardableResult
  public func openApp(mode: String, extraArg: String, environment: [String: String]) -> Bool {
    guard FileManager.default.fileExists(atPath: toolURL.path) else { return false }
    let request = AppLaunchRequest(
      mode: mode, errorType: String(extraArg.dropFirst("--error_type=".count)),
      word: environment[GenmaiConst.kWordRegisterEnvironmentName])
    Task {
      do {
        _ = try await launch(request, background: false)
      } catch {
        NSLog("Genmai: failed to launch GenmaiApp (%@): %@", mode, error.localizedDescription)
      }
    }
    return true
  }

  /// MacProcess::LaunchErrorMessageDialog.
  @discardableResult
  public func launchErrorMessageDialog(_ errorType: String) -> Bool {
    openApp(
      mode: AppScreen.errorMessageDialog.rawValue, extraArg: "--error_type=\(errorType)",
      environment: [:])
  }
}
