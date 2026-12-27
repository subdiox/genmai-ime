// The iOS app queues reloads for the next keyboard activation. On both platforms
// a separate, durable request per history clear survives a stopped input method.

import Foundation
import GenmaiBase

public enum ToolCommandQueue {
  // A distributed notification is only a wakeup. Persist each destructive
  // request until the engine processes it, including while the IME is stopped.
  // Separate files avoid losing a later request during acknowledgement.
  static func requestClear(_ command: String) -> Bool {
    let directory = URL(fileURLWithPath: SystemUtil.getUserProfileDirectory(), isDirectory: true)
    do {
      let file = directory.appendingPathComponent(".pending-\(UUID().uuidString).clear")
      try Data(command.utf8).write(to: file, options: .atomic)
      return true
    } catch {
      GenmaiLog.error("Cannot queue history removal: \(error)")
      return false
    }
  }

  static func pendingClears() -> [(URL, String)] {
    let directory = URL(fileURLWithPath: SystemUtil.getUserProfileDirectory(), isDirectory: true)
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return files.compactMap { url in
      guard url.lastPathComponent.hasPrefix(".pending-"), url.pathExtension == "clear",
        let command = try? String(contentsOf: url, encoding: .utf8),
        command == "clear_user_history" || command == "clear_user_prediction"
      else { return nil }
      return (url, command)
    }
  }

  static let fileName = "tool_commands"

  static var path: String { FileUtil.joinPath(SystemUtil.getUserProfileDirectory(), fileName) }

  /// Appends `command` to the queue. A command already queued is not queued twice.
  public static func post(_ command: String) {
    var commands = read()
    guard !commands.contains(command) else { return }
    commands.append(command)
    do {
      try Data(commands.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch {
      GenmaiLog.error("Cannot queue the tool command \(command): \(error)")
    }
  }

  /// Returns the queued commands in the order they were posted and empties the queue.
  public static func take() -> [String] {
    let commands = read()
    if !commands.isEmpty {
      try? FileManager.default.removeItem(atPath: path)
    }
    return commands
  }

  private static func read() -> [String] {
    guard let data = FileManager.default.contents(atPath: path) else { return [] }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
  }
}
