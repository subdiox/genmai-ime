// Tests of the welcome window's model (not part of Mozc).

import Foundation
import GenmaiClient
import Testing

@testable import GenmaiGUI

@MainActor
@Suite struct WelcomeModelTests {
  final class TempDir {
    let url = FileManager.default.temporaryDirectory.appending(path: "welcome-\(UUID())")
    var settings: URL { url.appending(path: AIConversionSettings.fileName) }
    var model: URL { url.appending(path: "model") }
    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
  }

  nonisolated static let release = GenmaiModelRelease(
    info: GenmaiModelInfo(version: "2.1.2", repository: "subdiox/genmai-90M", revision: "v2.1.2-coreml"),
    files: [
      .init(name: "config.json", size: 10, checksum: .gitBlob("00")),
      .init(name: "genmai-2.1.2-coreml-int8.zip", size: 1000, checksum: .sha256("00")),
    ])

  @Test(arguments: [false, true])
  func enablingAIInstallsTheModelAndTurnsItOn(upgrading: Bool) async throws {
    let dir = TempDir()
    let settings = AIConversionSettings(enabled: upgrading, candidateCount: 3, modelDirectory: dir.model.path)
    try settings.save(to: dir.settings)
    if upgrading {
      try FileManager.default.createDirectory(at: dir.model, withIntermediateDirectories: true)
      for name in ["genmai.mlmodelc", "config.json", "tokenizer.json", "genmai_coreml.json"] {
        try Data().write(to: dir.model.appending(path: name))
      }
      #expect(AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
      AIModelUpgrade.markShown(settingsURL: dir.settings)
    }
    let client = ConfigDialogMockClient()
    let model = WelcomeModel(client: client, settingsURL: dir.settings)
    #expect(model.aiState == .off)
    model.releaseFetcher = { size in
      #expect(size == .small)
      return Self.release
    }
    model.installer = { release, directory, progress in
      progress(.downloading(received: 500, total: 1000))
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      for f in AIModelStatus.requiredFiles {
        try Data().write(to: directory.appending(path: f))
      }
    }
    model.enableAI()
    #expect(model.aiState == .checking)
    while model.aiState != .enabled {
      if case .failed(let m) = model.aiState {
        Issue.record("failed: \(m)")
        return
      }
      await Task.yield()
    }
    #expect(AIConversionSettings.load(from: dir.settings).enabled)
    #expect(AIConversionSettings.load(from: dir.settings).candidateCount == 3)
    #expect(client.reloadCount == 1)
    // Opening it again shows AI as on.
    #expect(WelcomeModel(client: client, settingsURL: dir.settings).aiState == .enabled)
  }

  @Test func failureIsShownAndAIStaysOff() async throws {
    let dir = TempDir()
    try AIConversionSettings(modelDirectory: dir.model.path).save(to: dir.settings)
    let model = WelcomeModel(client: ConfigDialogMockClient(), settingsURL: dir.settings)
    model.releaseFetcher = { _ in throw AIModelInstallError.download("release list", status: 503) }
    model.enableAI()
    while model.aiState == .checking { await Task.yield() }
    #expect(model.aiState == .failed("downloading release list failed (HTTP 503)"))
    #expect(!AIConversionSettings.load(from: dir.settings).enabled)
  }

  @Test(arguments: ["genmai.mlmodelc", "genmai_0.mlmodelc", "genmai.mlpackage", "reader.mlmodelc"])
  func upgradeNoticeRequiresAnEnabledLegacyInstallation(program: String) throws {
    let dir = TempDir()
    let settings = AIConversionSettings(enabled: true, modelDirectory: dir.model.path)
    try settings.save(to: dir.settings)
    #expect(!AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    try FileManager.default.createDirectory(at: dir.model, withIntermediateDirectories: true)
    for name in ["config.json", "tokenizer.json", "genmai_coreml.json"] {
      try Data().write(to: dir.model.appending(path: name))
    }
    #expect(!AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    let files = program == "reader.mlmodelc" ? [program, "decoder.mlmodelc", "vocab.txt", "relwords.json"] : [program]
    for name in files { try Data().write(to: dir.model.appending(path: name)) }
    try AIConversionSettings(enabled: false, modelDirectory: dir.model.path).save(to: dir.settings)
    #expect(!AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    try settings.save(to: dir.settings)
    GenmaiWelcome.markShown(profile: dir.url.path)
    #expect(AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    // Launching the helper alone does not count. Dismissing it leaves the old installation intact.
    #expect(AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    AIModelUpgrade.markShown(settingsURL: dir.settings)
    #expect(!AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
    #expect(AIConversionSettings.load(from: dir.settings) == settings)
    #expect(FileManager.default.fileExists(atPath: dir.model.appending(path: program).path))
  }

  @Test func currentModelWithLegacyFilesDoesNotPrompt() throws {
    let dir = TempDir()
    try AIConversionSettings(enabled: true, modelDirectory: dir.model.path).save(to: dir.settings)
    try FileManager.default.createDirectory(at: dir.model, withIntermediateDirectories: true)
    for name in AIModelStatus.requiredFiles + ["genmai.mlmodelc"] {
      try Data().write(to: dir.model.appending(path: name))
    }
    #expect(!AIModelUpgrade.shouldOffer(settingsURL: dir.settings))
  }

  @Test func markerFile() {
    let dir = TempDir()
    #expect(!GenmaiWelcome.wasShown(profile: dir.url.path))
    GenmaiWelcome.markShown(profile: dir.url.path)
    #expect(GenmaiWelcome.wasShown(profile: dir.url.path))
  }

  @Test func strings() {
    for key in WelcomeStrings.Key.allCases {
      #expect(WelcomeStrings.english[key] != nil, "\(key)")
      #expect(WelcomeStrings.japanese[key] != nil, "\(key)")
    }
    #expect(WelcomeStrings.text(.title, language: .japanese) == "Genmai へようこそ")
  }
}
