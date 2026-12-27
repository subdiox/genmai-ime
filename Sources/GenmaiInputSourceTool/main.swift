import Foundation
import GenmaiInputSourceMaintenance

// No caller-supplied paths. This signed helper lives inside the system bundle.
// On uninstall it stays alive long enough to refresh TIS after removing itself.
let bundle = InputSourceMaintenance.systemBundle
switch Array(CommandLine.arguments.dropFirst()) {
case ["--register-system"] where geteuid() == 0:
  guard FileManager.default.fileExists(atPath: bundle.path),
    InputSourceMaintenance.register(bundle)
  else { exit(1) }
case ["--remove-system"] where geteuid() == 0:
  do {
    try InputSourceMaintenance.removeBundle(at: bundle, refresh: InputSourceMaintenance.refreshAfterRemoval)
    InputSourceMaintenance.reloadMenu(afterRemoval: true)
  } catch {
    NSLog("Could not remove Genmai: %@", error.localizedDescription)
    exit(1)
  }
case ["--reload-menu"] where geteuid() != 0:
  InputSourceMaintenance.reloadMenu(afterRemoval: false)
default:
  exit(2)
}
