import GenmaiClient
import Testing

@testable import GenmaiMac

@MainActor
@Suite struct InputModeSetupTests {
  typealias Mode = GenmaiInputMode
  typealias Action = SystemInputModes.Action

  private final class Fake {
    var state = SystemInputModes.State()
    var actions: [Action] = []
    var ignored: Set<Mode> = []
    var rejectSelection = false
    var autoEnable = false

    init(enabled: Set<Mode> = [], selected: Mode? = nil) {
      state.parentEnabled = !enabled.isEmpty
      state.available = Set(Mode.allCases)
      state.selectable = state.available
      state.enabled = enabled
      state.selected = selected
    }

    @MainActor
    var sources: SystemInputModes {
      SystemInputModes(
        read: { self.state },
        perform: { action in
          self.actions.append(action)
          switch action {
          case .enableParent:
            self.state.parentEnabled = true
            if self.autoEnable { self.state.enabled = self.state.available }
          case .enable(let mode):
            if !self.ignored.contains(mode) { self.state.enabled.insert(mode) }
          case .disable(let mode):
            self.state.enabled.remove(mode)
          case .select(let mode):
            guard !self.rejectSelection else { return false }
            self.state.selected = mode
          }
          return true
        })
    }
  }

  @Test func freshInstallSelectsHiraganaAfterEnablingChildren() {
    let fake = Fake()
    #expect(InputModeSetup.configure(fake.sources, updating: false))
    #expect(fake.actions == [.enableParent] + Mode.allCases.map(Action.enable) + [.select(.hiragana)])
    #expect(InputModeSetup.isValid(fake.state, updating: false))
  }

  @Test func unifiedRegistrationDoesNotRepeatRequests() {
    let fake = Fake()
    fake.autoEnable = true
    #expect(InputModeSetup.configure(fake.sources, updating: false))
    #expect(fake.actions == [.enableParent, .select(.hiragana)])
  }

  @Test func registeredBeforeUserSetupSelectsHiraganaOnlyOnFreshInstall() {
    let fake = Fake(enabled: [.hiragana, .roman])
    #expect(InputModeSetup.configure(fake.sources, updating: true))
    #expect(fake.actions.isEmpty)
    #expect(InputModeSetup.configure(fake.sources, updating: false))
    #expect(fake.actions == [.select(.hiragana)])
    #expect(fake.state.enabled == [.hiragana, .roman])
  }

  @Test func neverSelectsUnavailableOrUnselectableMode() {
    let fake = Fake()
    fake.ignored = [.hiragana]
    fake.state.selectable.remove(.katakana)
    #expect(InputModeSetup.configure(fake.sources, updating: false))
    #expect(fake.actions.last == .select(.halfKana))
    let denied = Fake()
    denied.ignored = Set(Mode.allCases)
    #expect(!InputModeSetup.configure(denied.sources, updating: false))
    #expect(!InputModeSetup.isValid(denied.state, updating: false))
    #expect(denied.state.selected == nil)
  }

  @Test func upgradeAndRepeatedRegistrationKeepExistingSelectionAndSubset() {
    let fake = Fake(enabled: [.hiragana, .roman], selected: .roman)
    #expect(InputModeSetup.configure(fake.sources, updating: true))
    #expect(InputModeSetup.configure(fake.sources, updating: false))
    #expect(InputModeSetup.isValid(fake.state, updating: true))
    #expect(fake.actions.isEmpty)
  }

  @Test func upgradeDoesNotRestoreRemovedInputMethod() {
    let fake = Fake()
    #expect(InputModeSetup.configure(fake.sources, updating: true))
    #expect(InputModeSetup.isValid(fake.state, updating: true))
    #expect(!InputModeSetup.isValid(fake.state, updating: false))
    #expect(fake.actions.isEmpty)
  }

  @Test func switchBeforeDisablingCurrentMode() {
    let fake = Fake(enabled: [.hiragana, .roman], selected: .roman)
    #expect(fake.sources.setEnabled(false, for: .roman))
    #expect(fake.actions == [.select(.hiragana), .disable(.roman)])
    #expect(!fake.sources.setEnabled(false, for: .hiragana))
    #expect(fake.state.enabled == [.hiragana])
    #expect(fake.sources.setEnabled(true, for: .halfKana))
    #expect(fake.state.selected == .hiragana)
  }

  @Test func keepSelectedSourceWhenSwitchFails() {
    let fake = Fake(enabled: [.hiragana, .katakana], selected: .hiragana)
    fake.rejectSelection = true
    #expect(!fake.sources.setEnabled(false, for: .hiragana))
    #expect(fake.actions == [.select(.katakana)])
    #expect(fake.state.enabled == [.hiragana, .katakana])
  }

  @Test func externalSourceAndOtherModesAreNotChanged() {
    let fake = Fake(enabled: [.katakana, .fullRoman])
    #expect(fake.sources.setEnabled(false, for: .katakana))
    #expect(fake.sources.setEnabled(false, for: .katakana))
    #expect(fake.actions == [.disable(.katakana)])
    #expect(fake.state.selected == nil)
  }
}
