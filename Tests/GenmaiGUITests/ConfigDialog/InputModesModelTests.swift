#if os(macOS)
  import GenmaiClient
  import Testing

  @testable import GenmaiGUI

  @MainActor
  @Suite struct InputModesModelTests {
    @Test func displaysOnlyConfirmedChangesAndRefreshesExternalSelection() {
      var state = SystemInputModes.State()
      state.parentEnabled = true
      state.available = Set(GenmaiInputMode.allCases)
      state.enabled = [.hiragana]
      let model = InputModesModel(sources: SystemInputModes(read: { state }, perform: { _ in false }))
      model.refresh()
      #expect(model.binding(for: .hiragana).wrappedValue)
      #expect(model.state?.canToggle(.hiragana) == false)
      model.change(.katakana, enabled: true)
      #expect(!model.binding(for: .katakana).wrappedValue)
      #expect(model.failed)
      state.enabled.insert(.katakana)
      model.refresh()
      #expect(model.binding(for: .katakana).wrappedValue)
      #expect(!model.failed)
    }

    @Test func retryIsLimitedToAnExplicitEnableOfAnApprovedIME() async throws {
      var state = SystemInputModes.State()
      state.parentEnabled = true
      state.available = Set(GenmaiInputMode.allCases)
      state.enabled = [.hiragana]
      var retries: [GenmaiInputMode] = []
      var sources = SystemInputModes(read: { state }, perform: { _ in true })
      sources.retryEnable = { mode in
        retries.append(mode)
        state.enabled.insert(mode)
        return true
      }
      let model = InputModesModel(sources: sources)
      model.refresh()
      model.change(.halfKana, enabled: true)
      for _ in 0..<60 where model.pending != nil { try await Task.sleep(for: .milliseconds(25)) }
      #expect(retries == [.halfKana])
      #expect(model.binding(for: .halfKana).wrappedValue)
      #expect(!model.failed)

      state.parentEnabled = false
      model.change(.roman, enabled: true)
      #expect(model.failed)
      #expect(retries == [.halfKana])
    }

    @Test func waitsForDelayedSystemPublication() async throws {
      var state = SystemInputModes.State()
      state.parentEnabled = true
      state.available = Set(GenmaiInputMode.allCases)
      state.enabled = [.hiragana]
      let model = InputModesModel(sources: SystemInputModes(read: { state }, perform: { _ in true }))
      model.refresh()
      model.change(.roman, enabled: true)
      #expect(!model.binding(for: .roman).wrappedValue)
      #expect(model.pending == .roman)
      state.enabled.insert(.roman)
      for _ in 0..<40 where model.pending != nil { try await Task.sleep(for: .milliseconds(25)) }
      #expect(model.pending == nil)
      #expect(model.binding(for: .roman).wrappedValue)
      #expect(!model.failed)
    }
  }
#endif
