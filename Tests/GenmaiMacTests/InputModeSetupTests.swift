import Foundation
import Testing
@testable import GenmaiMac

@MainActor
@Test func defaultModesAreAddedOncePerSetup() throws {
  let suite = UUID().uuidString
  let prefs = try #require(UserDefaults(suiteName: suite))
  defer { prefs.removePersistentDomain(forName: suite) }
  let modes = ["hiragana", "katakana", "halfKana", "fullRoman", "roman"]
  func missing(_ enabled: Set<String>) -> [String] {
    InputModeSetup.missing(defaults: modes, enabled: enabled, preferences: prefs)
  }
  #expect(missing([]).isEmpty)
  #expect(missing(["katakana"]) == modes.filter { $0 != "katakana" })
  #expect(missing(Set(modes)).isEmpty)
  prefs.set(true, forKey: InputModeSetup.preference)
  #expect(missing(["hiragana"]).isEmpty)
  #expect(missing([]).isEmpty)
  #expect(missing(["hiragana"]) == Array(modes.dropFirst()))
}

@MainActor
@Test func registrationOnlyExtendsTheUsersExistingGenmaiModes() {
  let other = ["Bundle ID": "other", "InputSourceKind": "Input Mode", "Input Mode": "kana"]
  let first = ["Bundle ID": "genmai", "InputSourceKind": "Input Mode", "Input Mode": "roman"]
  func additions(_ entries: [[String: String]]) -> [[String: String]] {
    InputModeSetup.additions(entries, id: "genmai", modes: ["kana", "roman"])
  }
  #expect(additions([other]).isEmpty)
  let new = additions([other, first])
  #expect(new == [["Bundle ID": "genmai", "InputSourceKind": "Input Mode", "Input Mode": "kana"]])
  #expect(additions([other, first] + new).isEmpty)
}
