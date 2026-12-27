#if os(macOS)
  import GenmaiClient
  import GenmaiMacObjC
  import SwiftUI

  /// macOS owns the enabled set. Do not mirror it in Genmai's conversion settings.
  @MainActor
  @Observable
  final class InputModesModel {
    private let sources: SystemInputModes
    private(set) var state: SystemInputModes.State?
    private(set) var pending: GenmaiInputMode?
    private(set) var failed = false

    init(sources: SystemInputModes = .settings { GenmaiEnableChildMode($0, $1) }) {
      self.sources = sources
    }

    func refresh() {
      let current = sources.read()
      if current != state { failed = false }
      state = current
    }

    func binding(for mode: GenmaiInputMode) -> Binding<Bool> {
      Binding(
        get: { self.state?.enabled.contains(mode) == true },
        set: { self.change(mode, enabled: $0) })
    }

    func change(_ mode: GenmaiInputMode, enabled: Bool) {
      guard pending == nil else { return }
      failed = false
      pending = mode
      let requested = sources.setEnabled(enabled, for: mode)
      refresh()
      if matches(mode, enabled: enabled) || !requested {
        finish(mode, enabled: enabled)
        return
      }
      // macOS can publish the new enabled set after the TIS call returns.
      Task {
        for attempt in 0..<10 {
          try? await Task.sleep(for: .milliseconds(150))
          refresh()
          if matches(mode, enabled: enabled) { break }
          if attempt == 0, enabled, state?.parentEnabled == true, state?.enabled.isEmpty == false,
            sources.retryEnable?(mode) == true
          {
            refresh()
            if matches(mode, enabled: true) { break }
          }
        }
        finish(mode, enabled: enabled)
      }
    }

    private func matches(_ mode: GenmaiInputMode, enabled: Bool) -> Bool {
      state?.parentEnabled == true && state?.enabled.contains(mode) == enabled
    }

    private func finish(_ mode: GenmaiInputMode, enabled: Bool) {
      pending = nil
      failed = !matches(mode, enabled: enabled)
    }
  }
#endif
