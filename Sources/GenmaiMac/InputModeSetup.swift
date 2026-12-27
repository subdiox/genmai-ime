import Carbon
import Foundation
import GenmaiClient

/// Mode registration is an installer action. Normal IME launches and TIS
/// notifications must never undo a user's changes in either settings app.
@MainActor
public enum InputModeSetup {
  public static func register(updating: Bool, bundle: Bundle = .main) -> Bool {
    guard bundle.bundleIdentifier == SystemInputModes.bundleID else { return false }
    let sources = SystemInputModes.live
    let result = TISRegisterInputSource(bundle.bundleURL as CFURL)
    if result != noErr { print("Genmai registration returned \(result)") }
    return configure(sources, updating: updating)
  }

  static func configure(_ sources: SystemInputModes, updating: Bool) -> Bool {
    guard let before = sources.read() else { return false }
    // A disabled parent on upgrade can be deliberate, too.
    if updating { return true }
    // A system registration can bring back an enabled Genmai while ABC is still
    // selected. Keep the user's subset, but finish selecting a mode on install.
    if !before.parentEnabled {
      guard sources.perform(.enableParent), let state = sources.read(), state.parentEnabled else {
        return false
      }
      for mode in GenmaiInputMode.allCases where !state.enabled.contains(mode) {
        _ = sources.setEnabled(true, for: mode)
      }
    }
    guard let after = sources.read(), after.parentEnabled,
      let first = GenmaiInputMode.allCases.first(where: {
        after.enabled.contains($0) && after.selectable.contains($0)
      })
    else { return false }
    return after.selected != nil || sources.perform(.select(first))
  }

  /// Check in a separate process, outside the registering process's TIS cache.
  public static func verify(updating: Bool = false) -> Bool {
    guard let state = SystemInputModes.live.read() else { return false }
    print("Genmai enabled modes: \(state.enabled.count)/\(GenmaiInputMode.allCases.count)")
    return isValid(state, updating: updating)
  }

  static func isValid(_ state: SystemInputModes.State, updating: Bool) -> Bool {
    if !state.parentEnabled { return updating }
    return !state.enabled.isDisjoint(with: state.selectable)
  }
}
