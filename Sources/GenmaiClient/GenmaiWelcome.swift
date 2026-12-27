import Foundation
import GenmaiBase

/// The graphical installer schedules the welcome window for the next IME
/// launch. Never start an optional model download during Installer's logout.
package enum GenmaiWelcome {
  private static func marker(_ profile: String, _ name: String) -> URL {
    URL(filePath: profile, directoryHint: .isDirectory).appending(path: name)
  }

  package static func wasShown(profile: String = SystemUtil.getUserProfileDirectory()) -> Bool {
    FileManager.default.fileExists(atPath: marker(profile, "welcome_shown").path)
  }

  package static func schedule(profile: String = SystemUtil.getUserProfileDirectory()) {
    guard !wasShown(profile: profile) else { return }
    try? Data().write(to: marker(profile, "welcome_pending"), options: .atomic)
  }

  package static func isPending(profile: String = SystemUtil.getUserProfileDirectory()) -> Bool {
    FileManager.default.fileExists(atPath: marker(profile, "welcome_pending").path) && !wasShown(profile: profile)
  }

  package static func markShown(profile: String = SystemUtil.getUserProfileDirectory()) {
    try? Data().write(to: marker(profile, "welcome_shown"), options: .atomic)
    try? FileManager.default.removeItem(at: marker(profile, "welcome_pending"))
  }
}
