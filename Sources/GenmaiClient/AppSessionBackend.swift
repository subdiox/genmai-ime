// The session backend used by the GenmaiApp process (config dialog, dictionary tool, word register, ...).
//
// In C++ the tools talk to mozc_server over IPC (GET_CONFIG / SET_CONFIG / RELOAD / CLEAR_USER_HISTORY ...).
// The Swift IME has no server process: the Genmai app reads and writes the config file through `ConfigHandler`
// directly and asks the IME process to reload via a distributed notification (`kReloadNotificationName`; on
// iOS the `ToolCommandQueue` file), which the IME answers with `SessionHandlerBackend.handleToolCommand`.
//
// Session commands (the word register dialog's reverse conversion: SEND_KEY ON, CONVERT_REVERSE, REVERT) go to
// an engine of the app's own (`SessionHandlerBackend`, created on first use). That engine never learns
// anything (the dialog only reverts), so it never writes the learning data the IME owns.

import Foundation
import GenmaiBase
import GenmaiCore
import GenmaiProtocol

/// Posted by the Genmai app process after it changed shared data (config, user dictionary).
/// The `object` is the command name ("reload", "pending_clear").
public let kReloadNotificationName = Notification.Name("io.github.subdiox.genmai.inputmethod.Japanese.Reload")

@MainActor
public final class AppSessionBackend: SessionBackend {
  private let notify: @MainActor (String) -> Void
  private let sessionBackendFactory: @MainActor () -> any SessionBackend
  private var sessionBackend: (any SessionBackend)?

  public init(
    notify: @escaping @MainActor (String) -> Void = AppSessionBackend.postDistributedNotification,
    sessionBackendFactory: @escaping @MainActor () -> any SessionBackend = { SessionHandlerBackend() }
  ) {
    self.notify = notify
    self.sessionBackendFactory = sessionBackendFactory
  }

  private func session() -> any SessionBackend {
    if let sessionBackend {
      return sessionBackend
    }
    let backend = sessionBackendFactory()
    sessionBackend = backend
    return backend
  }

  /// Asks the IME to run `command`: a distributed notification on macOS, the `ToolCommandQueue` that the
  /// keyboard extension reads on iOS.
  public static func postDistributedNotification(_ command: String) {
    #if os(macOS)
      DistributedNotificationCenter.default().postNotificationName(
        kReloadNotificationName, object: command, userInfo: nil, deliverImmediately: true)
    #else
      if command != "pending_clear" { ToolCommandQueue.post(command) }
    #endif
  }

  /// A client for the Genmai app process.
  public static func makeClient() -> InProcessClient {
    InProcessClient(
      backend: AppSessionBackend(),
      initialConfig: ConfigHandler.getCopiedConfig(),
      directModeKeysExtractor: { _ in [] })
  }

  public func evalCommand(_ input: Input) -> Output? {
    switch input.type {
    case .createSession, .deleteSession, .sendKey, .testSendKey, .sendCommand:
      return session().evalCommand(input)
    default:
      break
    }
    var output = Output()
    output.id = input.id
    output.errorCode = .sessionSuccess
    switch input.type {
    case .getConfig:
      ConfigHandler.reload()
      output.config = ConfigHandler.getCopiedConfig()
    case .setConfig:
      guard ConfigHandler.saveConfig(input.config) else { return nil }
      notify("reload")
    case .reload:
      ConfigHandler.reload()
      notify("reload")
    case .clearUserHistory, .clearUserPrediction:
      let name = input.type == .clearUserHistory ? "clear_user_history" : "clear_user_prediction"
      guard ToolCommandQueue.requestClear(name) else { return nil }
      notify("pending_clear")
    default:
      break
    }
    return output
  }
}
