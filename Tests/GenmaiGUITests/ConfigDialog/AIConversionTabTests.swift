// Tests of the config dialog's AI tab (not part of Mozc): ai_conversion.json load / save with the dialog
// buttons, reset, the model status line and the strings.

import Foundation
import GenmaiClient
import Synchronization
import Testing

@testable import GenmaiGUI

@MainActor
@Suite struct AIConversionTabTests {
  /// A temporary directory with an `ai_conversion.json` path in it.
  final class TempDir {
    let url = FileManager.default.temporaryDirectory.appending(path: "ai-tab-\(UUID())")
    var settings: URL { url.appending(path: AIConversionSettings.fileName) }
    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
  }

  @Test func failedSettingsSaveCanBeRetried() throws {
    let dir = TempDir()
    let parent = dir.url.appending(path: "missing")
    let url = parent.appending(path: AIConversionSettings.fileName)
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: url)
    model.aiValues.candidateCount = 4
    #expect(!model.accept())
    #expect(model.hasPendingChanges)
    #expect(model.pendingMessage?.kind == .critical)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    #expect(model.accept())
    #expect(AIConversionSettings.load(from: url).candidateCount == 4)
  }

  @Test func loadsEditsAndSavesWithTheConfig() throws {
    let dir = TempDir()
    try AIConversionSettings(enabled: false, candidateCount: 3).save(to: dir.settings)
    let client = ConfigDialogMockClient()
    let model = ConfigDialogModel(client: client, aiSettingsURL: dir.settings)
    #expect(model.aiValues.candidateCount == 3)
    #expect(!model.hasPendingChanges)

    model.aiValues.enabled = true
    model.aiValues.candidateCount = 4
    #expect(model.hasPendingChanges)
    model.apply()
    let saved = AIConversionSettings.load(from: dir.settings)
    #expect(saved.enabled)
    #expect(saved.candidateCount == 4)
    // SET_CONFIG is still sent: that is what makes the IME reload (and re-read the AI settings).
    #expect(client.setConfigCalls.count == 1)
  }

  @Test func unchangedSettingsAreNotWritten() {
    let dir = TempDir()
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: dir.settings)
    #expect(model.aiValues == AIConversionSettings())
    model.apply()
    #expect(!FileManager.default.fileExists(atPath: dir.settings.path))
  }

  @Test func resetToDefaultsDisablesAI() throws {
    let dir = TempDir()
    try AIConversionSettings(enabled: true).save(to: dir.settings)
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: dir.settings)
    model.performResetToDefaults()
    #expect(model.aiValues == AIConversionSettings())
    #expect(model.accept())
    #expect(AIConversionSettings.load(from: dir.settings) == AIConversionSettings())
  }

  /// Fake model files (as `AIModelStatus.check` sees an installed model).
  nonisolated static func makeModel(in directory: URL, info: GenmaiModelInfo? = nil) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for f in AIModelStatus.requiredFiles {
      try Data().write(to: directory.appending(path: f))
    }
    try info?.save(to: directory)
  }

  @Test func modelStatus() throws {
    let dir = TempDir()
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: dir.settings)
    model.aiValues.modelDirectory = dir.url.path
    #expect(!model.aiModelStatus().isFound)
    #expect(AIStrings.modelStatus(model.aiModelStatus(), language: .english) == "No model is installed.")
    #expect(AIStrings.rowStatus(model.aiModelStatus(), language: .english) == "Not installed")
    try Self.makeModel(in: dir.url)
    model.refreshAIModelStatus()
    #expect(model.aiModelStatus().isFound)
    #expect(model.aiModelStatus().needsInstall(Self.release))  // no genmai_model.json
    #expect(
      AIStrings.modelStatus(model.aiModelStatus(), language: .japanese) == "モデルがインストールされています（バージョン不明）。")
    try Self.release.info.save(to: dir.url)
    model.refreshAIModelStatus()
    // The folder is not shown: it is managed by the installer.
    #expect(
      AIStrings.modelStatus(model.aiModelStatus(), language: .japanese) == "バージョン 2.1.2 がインストールされています。")
    #expect(
      AIStrings.rowStatus(model.aiModelStatus(), language: .english)
        == "Version 2.1.2 installed")
  }

  nonisolated static let release = GenmaiModelRelease(
    info: GenmaiModelInfo(version: "2.1.2", repository: "subdiox/genmai-90M", revision: "v2.1.2-coreml"),
    files: [
      .init(name: "config.json", size: 10, checksum: .gitBlob("00")),
      .init(name: "genmai-2.1.2-coreml-int8.zip", size: 1000, checksum: .sha256("00")),
    ])
  nonisolated static let smallRelease = GenmaiModelRelease(
    info: GenmaiModelInfo(version: "2.0.1", repository: "subdiox/genmai-90M", revision: "v2.0.1-coreml"),
    files: release.files)

  @Test func looksUpTheLatestReleases() async {
    let dir = TempDir()
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: dir.settings)
    #expect(model.aiModelLatest[.small] == nil)
    model.aiModelReleaseFetcher = { _ in throw AIModelInstallError.download("release list", status: 503) }
    await model.checkLatestAIModels()
    #expect(model.aiModelLatest[.small] == .failed("downloading release list failed (HTTP 503)"))
    model.installAIModel(.small)  // nothing to install
    #expect(model.aiModelInstall == .idle)
    model.aiModelReleaseFetcher = { _ in Self.release }
    await model.checkLatestAIModels()
    #expect(model.aiModelLatest[.small] == .available(Self.release))
    // not looked up again unless forced
    model.aiModelReleaseFetcher = { _ in throw CancellationError() }
    await model.checkLatestAIModels()
    #expect(model.aiModelLatest[.small] == .available(Self.release))
    await model.checkLatestAIModel(.small, force: true)
    #expect(model.aiModelLatest[.small] != .available(Self.release))
  }

  @Test func installsEachModelIntoItsDirectoryAndTellsTheIMEToReload() async throws {
    let dir = TempDir()
    let client = ConfigDialogMockClient()
    let model = ConfigDialogModel(client: client, aiSettingsURL: dir.settings)
    model.aiValues.modelDirectory = dir.url.appending(path: "model").path
    model.aiModelReleaseFetcher = { _ in Self.release }
    await model.checkLatestAIModels()
    #expect(model.aiModelStatus(.small).needsInstall(Self.release))
    let installed = Mutex<[URL]>([])
    model.aiModelInstaller = { release, directory, progress in
      progress(.downloading(received: 500, total: 1000))
      progress(.installing)
      progress(.preparing)
      try Self.makeModel(in: directory, info: release.info)
      installed.withLock { $0.append(directory) }
    }
    #expect(model.aiExplanation == .downloadToEnable)
    model.aiConversionEnabled = true
    #expect(!model.aiValues.enabled)
    model.installAIModel(.small)
    #expect(!model.aiConversionEnabled)
    #expect(model.aiExplanation == .settingUp)
    #expect(model.aiModelInstall.isRunning)
    #expect(model.aiModelInstallSize == .small)
    model.installAIModel(.small)  // one at a time
    while model.aiModelInstall.isRunning { await Task.yield() }
    #expect(model.aiModelInstall == .idle)
    #expect(model.aiModelStatus(.small) == .found(model.aiValues.resolvedModelDirectory, info: Self.release.info))
    #expect(!model.aiModelStatus(.small).needsInstall(Self.release))
    #expect(client.reloadCount == 1)
    #expect(model.aiConversionEnabled)
    #expect(model.aiExplanation == .explanation)
    #expect(AIConversionSettings.load(from: dir.settings) == model.aiValues)
    #expect(installed.withLock { $0 } == [dir.url.appending(path: "model", directoryHint: .isDirectory)])
    #expect(AIConversionSettings().modelDirectory(for: .small).lastPathComponent == "genmai-90M")
    #expect(AIStrings.releaseText(.download, Self.smallRelease, language: .english) == "Download")
    #expect(AIStrings.installPhase(.preparing, language: .japanese).contains("60 秒以上"))
  }

  @Test func staleEnabledSettingAndDisabledUpdate() async throws {
    let dir = TempDir()
    let path = dir.url.appending(path: "model")
    try AIConversionSettings(enabled: true, modelDirectory: path.path).save(to: dir.settings)
    let client = ConfigDialogMockClient()
    let model = ConfigDialogModel(client: client, aiSettingsURL: dir.settings)
    #expect(!model.aiConversionEnabled)
    model.aiModelReleaseFetcher = { _ in Self.release }
    model.aiModelInstaller = { release, directory, _ in try Self.makeModel(in: directory, info: release.info) }
    await model.checkLatestAIModels()
    model.installAIModel(.small)
    while model.aiModelInstall.isRunning { await Task.yield() }
    #expect(model.aiConversionEnabled)
    #expect(client.reloadCount == 1)
    model.aiConversionEnabled = false
    try Self.smallRelease.info.save(to: path)
    model.refreshAIModelStatus()
    model.installAIModel(.small)
    while model.aiModelInstall.isRunning { await Task.yield() }
    #expect(!model.aiConversionEnabled)
    #expect(!AIConversionSettings.load(from: dir.settings).enabled)
    #expect(client.reloadCount == 2)
  }

  @Test func failedOrCancelledInstallation() async throws {
    let dir = TempDir()
    let client = ConfigDialogMockClient()
    let model = ConfigDialogModel(client: client, aiSettingsURL: dir.settings)
    model.aiValues.modelDirectory = dir.url.path
    model.aiModelReleaseFetcher = { _ in Self.release }
    await model.checkLatestAIModel(.small)
    model.aiModelInstaller = { _, _, _ in
      throw AIModelInstallError.download("genmai-2.1.2-coreml-int8.zip", status: 404)
    }
    model.installAIModel(.small)
    while model.aiModelInstall.isRunning { await Task.yield() }
    #expect(model.aiModelInstall == .failed("downloading genmai-2.1.2-coreml-int8.zip failed (HTTP 404)"))
    #expect(client.reloadCount == 0)

    model.aiModelInstaller = { _, _, _ in try await Task.sleep(for: .seconds(60)) }
    model.installAIModel(.small)
    #expect(model.aiModelInstall.isRunning)
    model.cancelAIModelInstall()
    while model.aiModelInstall.isRunning { await Task.yield() }
    #expect(model.aiModelInstall == .idle)
    #expect(!model.aiModelStatus().isFound)
    #expect(client.reloadCount == 0)
    #expect(!model.aiConversionEnabled)
    #expect(!model.aiValues.enabled)
  }

  @Test func removesOnlyTheChosenModelsFiles() throws {
    let dir = TempDir()
    let client = ConfigDialogMockClient()
    let model = ConfigDialogModel(client: client, aiSettingsURL: dir.settings)
    let modelDir = dir.url.appending(path: "model")
    model.aiValues.modelDirectory = modelDir.path
    try Self.makeModel(in: modelDir, info: Self.release.info)
    try Data().write(to: modelDir.appending(path: "notes.txt"))
    model.refreshAIModelStatus()
    #expect(model.aiModelStatus().isFound)

    model.aiConversionEnabled = true
    model.apply()
    #expect(AIConversionSettings.load(from: dir.settings).enabled)
    model.removeAIModel(.small)
    #expect(model.pendingMessage?.kind == .question)
    #expect(model.pendingMessage?.text == AIStrings.text(.removeConfirm))
    #expect(model.aiModelStatus().isFound)  // nothing happens before the answer
    model.performRemoveAIModel(.small)
    #expect(!model.aiModelStatus().isFound)
    #expect(client.reloadCount == 1)
    #expect(!model.aiConversionEnabled)
    #expect(!AIConversionSettings.load(from: dir.settings).enabled)
    #expect(try FileManager.default.contentsOfDirectory(atPath: modelDir.path) == ["notes.txt"])

    // an otherwise empty model directory is removed too
    try FileManager.default.removeItem(at: modelDir.appending(path: "notes.txt"))
    try Self.makeModel(in: modelDir)
    model.refreshAIModelStatus()
    model.performRemoveAIModel(.small)
    #expect(!FileManager.default.fileExists(atPath: modelDir.path))
  }

  @Test func removeIsOfferedOnlyForAnInstalledModel() {
    let dir = TempDir()
    let model = ConfigDialogModel(client: ConfigDialogMockClient(), aiSettingsURL: dir.settings)
    model.aiValues.modelDirectory = dir.url.appending(path: "none").path
    model.removeAIModel(.small)
    #expect(model.pendingMessage == nil)
  }

  @Test func installStrings() {
    let downloading = AIStrings.installPhase(.downloading(received: 0, total: 1_000_000_000), language: .english)
    #expect(downloading == "Downloading…")
    let note = AIStrings.downloadNote(Self.release, language: .japanese)
    #expect(note.contains("Hugging Face") && !note.contains("90M") && !note.contains("MB"))
    #expect(AIStrings.modelStatus(.found(URL(filePath: "/x"), info: nil), language: .japanese).contains("不明"))
  }

  @Test func everyStringIsTranslated() {
    for key in AIStrings.Key.allCases {
      #expect(AIStrings.english[key] != nil, "\(key)")
      #expect(AIStrings.japanese[key] != nil, "\(key)")
    }
    #expect(AIStrings.text(.enable, language: .japanese) == "AI 変換を使う")
    #expect(!AIStrings.text(.explanation, language: .english).contains("[ProductName]"))
  }

  @Test func pickerItems() {
    #expect(ConfigDialogModel.aiCandidatePickerItems.map(\.0) == Array(AIConversionSettings.candidateCountRange))
  }
}
