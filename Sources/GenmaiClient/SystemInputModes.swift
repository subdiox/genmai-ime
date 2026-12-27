#if os(macOS)
  import Carbon
  import Foundation

  /// These generic IMK identifiers also belong to other Japanese input methods.
  /// Only operate on sources owned by our bundle.
  package enum GenmaiInputMode: String, CaseIterable, Identifiable, Sendable {
    case hiragana = "com.apple.inputmethod.Japanese"
    case katakana = "com.apple.inputmethod.Japanese.Katakana"
    case halfKana = "com.apple.inputmethod.Japanese.HalfWidthKana"
    case fullRoman = "com.apple.inputmethod.Japanese.FullWidthRoman"
    case roman = "com.apple.inputmethod.Roman"

    package var id: Self { self }
  }

  /// A fresh snapshot for each operation. Do not store TIS references across a registration change.
  @MainActor
  package struct SystemInputModes {
    package typealias Mode = GenmaiInputMode
    package static let bundleID = "io.github.subdiox.genmai.inputmethod.Japanese"
    package static let changed = Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String)

    package struct State: Equatable {
      package var parentEnabled = false
      package var available: Set<Mode> = []
      package var enabled: Set<Mode> = []
      package var selectable: Set<Mode> = []
      package var selected: Mode?

      package init() {}

      package func canToggle(_ mode: Mode) -> Bool {
        guard parentEnabled, available.contains(mode) else { return false }
        if !enabled.contains(mode) { return true }
        return enabled.count > 1 && (selected != mode || replacement(for: mode) != nil)
      }

      fileprivate func replacement(for mode: Mode) -> Mode? {
        Mode.allCases.first { $0 != mode && enabled.contains($0) && selectable.contains($0) }
      }
    }

    package enum Action: Equatable {
      case enableParent
      case enable(Mode)
      case disable(Mode)
      case select(Mode)
    }

    package let read: () -> State?
    package let perform: (Action) -> Bool
    package var retryEnable: ((Mode) -> Bool)?

    package init(read: @escaping () -> State?, perform: @escaping (Action) -> Bool) {
      self.read = read
      self.perform = perform
    }

    /// If the current mode is being removed, switch to another Genmai mode first.
    /// A successful TIS status alone doesn't mean macOS actually applied a change.
    package func setEnabled(_ value: Bool, for mode: Mode) -> Bool {
      guard let state = read(), state.parentEnabled, state.available.contains(mode) else { return false }
      if state.enabled.contains(mode) == value { return true }
      guard state.canToggle(mode) else { return false }
      if !value && state.selected == mode {
        guard let next = state.replacement(for: mode), perform(.select(next)),
          let current = read(), current.selected == next, current.canToggle(mode)
        else { return false }
      }
      return perform(value ? .enable(mode) : .disable(mode))
    }

    package static var live: Self {
      Self(read: { Sources()?.state }, perform: { Sources()?.apply($0) == true })
    }

    /// Only the settings app opts in to this fallback. Resolve both TIS objects
    /// again and never use it to register or enable an input method.
    package static func settings(retry: @escaping (TISInputSource, TISInputSource) -> Bool) -> Self {
      var api = live
      api.retryEnable = { mode in
        guard let sources = Sources(), let child = sources.modes[mode] else { return false }
        let current = sources.state
        guard current.parentEnabled, !current.enabled.isEmpty, current.canToggle(mode),
          !current.enabled.contains(mode)
        else { return false }
        return retry(sources.parent, child)
      }
      return api
    }

    @MainActor
    private struct Sources {
      let parent: TISInputSource
      var modes: [Mode: TISInputSource] = [:]

      init?() {
        guard let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource]
        else { return nil }
        var owner: TISInputSource?
        for source in list where source.string(kTISPropertyBundleID) == bundleID {
          if source.string(kTISPropertyInputSourceID) == bundleID {
            owner = source
          } else if let id = source.string(kTISPropertyInputModeID), let mode = Mode(rawValue: id) {
            modes[mode] = source
          }
        }
        guard let owner else { return nil }
        parent = owner
      }

      var state: State {
        var result = State()
        result.parentEnabled = parent.flag(kTISPropertyInputSourceIsEnabled)
        for (mode, source) in modes {
          if source.flag(kTISPropertyInputSourceIsEnableCapable) { result.available.insert(mode) }
          if source.flag(kTISPropertyInputSourceIsEnabled) { result.enabled.insert(mode) }
          if source.flag(kTISPropertyInputSourceIsSelectCapable) { result.selectable.insert(mode) }
          if source.flag(kTISPropertyInputSourceIsSelected) { result.selected = mode }
        }
        return result
      }

      func apply(_ action: Action) -> Bool {
        let status: OSStatus
        switch action {
        case .enableParent:
          status = TISEnableInputSource(parent)
        case .enable(let mode):
          guard let source = modes[mode], state.parentEnabled else { return false }
          status = TISEnableInputSource(source)
        case .disable(let mode):
          guard let source = modes[mode], state.canToggle(mode), state.selected != mode else { return false }
          status = TISDisableInputSource(source)
        case .select(let mode):
          guard let source = modes[mode], state.parentEnabled, state.enabled.contains(mode),
            state.selectable.contains(mode)
          else { return false }
          status = TISSelectInputSource(source)
        }
        if status != noErr { NSLog("Genmai input source %@ failed (%d)", String(describing: action), status) }
        return status == noErr
      }
    }
  }

  extension TISInputSource {
    fileprivate func string(_ key: CFString) -> String? {
      guard let pointer = TISGetInputSourceProperty(self, key) else { return nil }
      return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }

    fileprivate func flag(_ key: CFString) -> Bool {
      guard let pointer = TISGetInputSourceProperty(self, key) else { return false }
      return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(pointer).takeUnretainedValue())
    }
  }
#endif
