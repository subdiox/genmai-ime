import Carbon
import Foundation

/// macOS can enable the parent and just one mode even when all modes
/// declare tsInputModeDefaultStateKey. Complete setup once per user.
@MainActor
public enum InputModeSetup {
  static let preference = "DidRegisterSystemInputModes"

  static func missing(
    defaults: [String], enabled: Set<String>, preferences: UserDefaults
  ) -> [String] {
    guard !enabled.isEmpty else {
      preferences.removeObject(forKey: preference)
      return []
    }
    guard !preferences.bool(forKey: preference) else { return [] }
    return defaults.filter { !enabled.contains($0) }
  }

  // On newer macOS versions TIS can return noErr without persisting the
  // modes. Only extend an existing third-party list containing this IME.
  static func additions(_ entries: [[String: Any]], id: String, modes: [String]) -> [[String: String]] {
    let present = Set(
      entries.compactMap { entry -> String? in
        guard entry["Bundle ID"] as? String == id, entry["InputSourceKind"] as? String == "Input Mode"
        else { return nil }
        return entry["Input Mode"] as? String
      })
    guard !present.isDisjoint(with: modes) else { return [] }
    return modes.filter { !present.contains($0) }.map {
      ["Bundle ID": id, "InputSourceKind": "Input Mode", "Input Mode": $0]
    }
  }

  private static func persistIfNeeded(id: String, modes: [String]) -> Bool {
    let domain = "com.apple.inputsources" as CFString
    let key = "AppleEnabledThirdPartyInputSources" as CFString
    func read() -> [[String: Any]]? {
      CFPreferencesCopyAppValue(key, domain) as? [[String: Any]]
    }
    guard let entries = read() else { return false }
    let extra = additions(entries, id: id, modes: modes)
    guard !extra.isEmpty else { return false }
    guard let current = read(), NSArray(array: current).isEqual(to: entries) else { return false }
    CFPreferencesSetAppValue(key, (entries + extra) as CFArray, domain)
    guard CFPreferencesAppSynchronize(domain), let saved = read(),
      NSArray(array: saved).isEqual(to: entries + extra)
    else { return false }
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
      object: nil, userInfo: nil, deliverImmediately: true)
    return true
  }

  private static func defaultModes(_ bundle: Bundle) -> [String] {
    guard let info = bundle.infoDictionary?["ComponentInputModeDict"] as? [String: Any],
      let order = info["tsVisibleInputModeOrderedArrayKey"] as? [String],
      let modes = info["tsInputModeListKey"] as? [String: [String: Any]]
    else { return [] }
    return order.filter { modes[$0]?["tsInputModeDefaultStateKey"] as? Bool == true }
  }

  /// Called in a fresh process so the registering process's TIS cache cannot
  /// make a failed registration look successful.
  public static func verify(bundle: Bundle = .main) -> Bool {
    let expected = defaultModes(bundle)
    guard let id = bundle.bundleIdentifier, !expected.isEmpty,
      let sources = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource]
    else { return false }
    let enabled = Set(
      sources.compactMap { source -> String? in
        guard let owner = TISGetInputSourceProperty(source, kTISPropertyBundleID),
          Unmanaged<CFString>.fromOpaque(owner).takeUnretainedValue() as String == id,
          let mode = TISGetInputSourceProperty(source, kTISPropertyInputModeID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(mode).takeUnretainedValue() as String
      })
    let missing = expected.filter { !enabled.contains($0) }
    print("Genmai enabled modes: \(expected.count - missing.count)/\(expected.count), missing: \(missing)")
    return missing.isEmpty
  }

  public static func configure(
    bundle: Bundle = .main, preferences: UserDefaults = .standard, installing: Bool = false
  ) {
    guard let id = bundle.bundleIdentifier,
      let sources = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource]
    else { return }
    let defaults = defaultModes(bundle)
    guard !defaults.isEmpty else { return }
    var available: [String: TISInputSource] = [:]
    var enabled = Set<String>()
    for source in sources {
      func string(_ key: CFString) -> String? {
        guard let p = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
      }
      guard string(kTISPropertyBundleID) == id, let mode = string(kTISPropertyInputModeID),
        let flag = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled)
      else { continue }
      available[mode] = source
      if CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(flag).takeUnretainedValue()) {
        enabled.insert(mode)
      }
    }
    guard !available.isEmpty else { return }
    // The installer has just enabled the parent. Its modes may still all
    // be off, or a previous installer may have left a partial registration.
    let pending: [String]
    if installing {
      pending = defaults.filter { !enabled.contains($0) }
    } else {
      pending = missing(defaults: defaults, enabled: enabled, preferences: preferences)
      guard !enabled.isEmpty, !preferences.bool(forKey: preference) else { return }
    }
    for mode in pending {
      guard let source = available[mode] else { continue }
      let status = TISEnableInputSource(source)
      if status != noErr { print("Genmai could not enable \(mode): \(status)") }
    }
    guard defaults.allSatisfy({ available[$0] != nil }) else { return }
    if !pending.isEmpty && !persistIfNeeded(id: id, modes: defaults) {
      guard
        pending.allSatisfy({ mode in
          guard let source = available[mode],
            let p = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled)
          else { return false }
          return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
        })
      else { return }
    }
    preferences.set(true, forKey: preference)
  }
}
