import Carbon
import Foundation

/// Refresh the TIS cache in the caller's domain. Only the console user's
/// GenmaiIME process may enable or select input modes.
package enum InputSourceMaintenance {
  package static let systemBundle = URL(fileURLWithPath: "/Library/Input Methods/Genmai.app", isDirectory: true)
  package static let helper = "Contents/Helpers/GenmaiInputSourceTool"

  package static func register(_ bundle: URL) -> Bool {
    let status = TISRegisterInputSource(bundle as CFURL)
    if status != noErr { NSLog("Genmai input source registration returned %d", status) }
    return status == noErr
  }

  /// macOS 27 rescans the input method directories even if this URL has just
  /// disappeared. Older systems may reject a missing URL. A failed refresh
  /// must not cause the uninstaller to retry a successful removal.
  package static func refreshAfterRemoval(_ bundle: URL) {
    if !register(bundle) {
      NSLog("Genmai was removed. Log out and back in if the input menu still lists it.")
    }
  }

  /// The system helper always uses the fixed system location. Tests use a
  /// disposable directory and a mock refresh, with no live TIS calls.
  package static func removeBundle(at bundle: URL, refresh: (URL) -> Void) throws {
    guard try bundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
      let info = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: bundle.appending(path: "Contents/Info.plist")), format: nil) as? [String: Any],
      info["CFBundleIdentifier"] as? String == "io.github.subdiox.genmai.inputmethod.Japanese"
    else { throw CocoaError(.fileReadCorruptFile) }
    try FileManager.default.removeItem(at: bundle)
    refresh(bundle)
  }

  /// Existing menu processes can keep showing the old list even after TIS
  /// enumerates the right sources. Target only the active GUI session.
  package static func reloadMenu(afterRemoval: Bool) {
    var console = stat()
    guard stat("/dev/console", &console) == 0, console.st_uid != 0,
      geteuid() == 0 || geteuid() == console.st_uid
    else { return }
    let uid = String(console.st_uid)
    func run(_ executable: String, _ arguments: [String]) {
      let process = Process()
      if geteuid() == 0 {
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["asuser", uid, "/usr/bin/sudo", "-n", "-H", "-u", "#" + uid, executable] + arguments
      } else {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
      }
      do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 && executable == "/bin/launchctl" {
          NSLog("Genmai could not refresh %@", arguments.last ?? executable)
        }
      } catch {
        NSLog("Genmai could not run %@: %@", executable, error.localizedDescription)
      }
    }
    if afterRemoval {
      run("/usr/bin/killall", ["-q", "GenmaiIME"])
    }
    for agent in ["TextInputMenuAgent", "TextInputSwitcher"] {
      run("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/com.apple.\(agent)"])
    }
  }
}
