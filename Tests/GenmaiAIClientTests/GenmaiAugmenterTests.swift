// Model-backed tests of the genmai augmenter and of AI conversion in the real session layer.
// Skipped when the genmai model (GENMAI_MODEL_DIR or the IME's default directory)
// or Data/genmai.data is missing.

import Foundation
import GenmaiAI
import GenmaiBase
import GenmaiClient
import GenmaiCore
import GenmaiProtocol
import Testing

@testable import GenmaiAIClient

enum ModelPaths {
  static let repoRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  static let modelDirectory: URL? = {
    var dirs: [URL] = []
    if let e = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] { dirs.append(URL(filePath: e)) }
    dirs += AIModelSize.allCases.map(AIConversionSettings.defaultModelDirectory(for:))
    return dirs.first { AIModelStatus.check($0).isFound }
  }()
  static var modelAvailable: Bool { modelDirectory != nil }
  static var ossDataAvailable: Bool { FileManager.default.fileExists(atPath: OssDataManager.defaultDataPath) }
}

/// One loaded augmenter shared by the tests.
enum SharedAugmenter {
  static let settings = AIConversionSettings(
    enabled: true, modelDirectory: ModelPaths.modelDirectory?.path)
  static let augmenter: GenmaiAugmenter = {
    let a = GenmaiAugmenter()
    a.setDictionary(Task { try? AIDictionaryScorer(dataManager: OssDataManager.create()) })
    a.configure(settings)
    return a
  }()
}

@Suite(
  .serialized, .enabled(if: ModelPaths.modelAvailable && ModelPaths.ossDataAvailable, "the genmai model is missing"))
struct GenmaiAugmenterTests {
  @Test func contextChangesTheWinner() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    #expect(try await a.convert(reading: "こうえん", context: "近くの", maxResults: 1) == ["公園"])
    #expect(try await a.convert(reading: "コウエン", context: "大学での", maxResults: 1) == ["講演"])
  }

  @Test func loadsAndConverts() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    #expect(a.status == .ready)
    let texts = try await a.convert(reading: "きょうははやめにかえります", context: "", maxResults: 3)
    #expect(texts.first == "今日は早めに帰ります")
    #expect(texts.count <= 3)
    #expect(Set(texts).count == texts.count)
  }

  @Test func dictionaryReloadDropsReadyResults() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let reading = "あざみひら"
    a.prepare(reading: reading, context: "")
    await a.waitForPreparation()
    #expect(a.readyResult(reading: reading, context: "", maxResults: 1) != nil)
    a.invalidateDictionaryResults()
    #expect(a.readyResult(reading: reading, context: "", maxResults: 1) == nil)
  }

  @Test func preparedAndSpeculativeResultsEqualADirectConversion() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let reading = "だんせいせいねんしにおけるだんせいゆういのせいいしき、そしてじょせいのしてんからみたひょうげん"
    let context = "青年誌で描くことが多いが、"
    let scorer = try AIDictionaryScorer(dataManager: OssDataManager.create())
    let converter = try GenmaiConverter(
      directory: try #require(ModelPaths.modelDirectory), dictionary: GenmaiDictionary(scorer))
    let candidates = try await converter.convert(reading, context: context)
    let direct = candidates.map(\.text)
    // Typing: every prefix is prepared; the last one is converted speculatively after the pause.
    for n in stride(from: 4, through: reading.count, by: 4) {
      a.prepare(reading: String(reading.prefix(n)), context: context)
    }
    a.prepare(reading: reading, context: context)
    await a.waitForPreparation()
    let start = ContinuousClock.now
    let texts = try await a.convert(reading: reading, context: context, maxResults: 5)
    #expect(ContinuousClock.now - start < .milliseconds(50))  // cached
    #expect(texts == Array(direct.prefix(5)))
  }

  /// `resultUpdate` (the suggestion window refresh): a task while the speculation of the reading is in flight
  /// that reports the completed conversion shared with the conversion key.
  @Test func resultUpdatePublishesOneFullConversion() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let reading = "はしをわたりはじめた"
    let context = "resultUpdate"
    #expect(a.resultUpdate(reading: reading, context: context) == nil)
    a.prepare(reading: reading, context: context)
    let update = try #require(a.resultUpdate(reading: reading, context: context))
    #expect(await update.value)
    #expect(a.readyResult(reading: reading, context: context, maxResults: 1) != nil)
    #expect(a.resultUpdate(reading: "べつのよみ", context: context) == nil)
    #expect(a.resultInfo(reading: reading, context: context)?.latency != nil)
    #expect(a.resultUpdate(reading: reading, context: context) == nil)
  }

  /// Speculation on every keystroke: each `prepare` cancels the previous speculative conversion (latest wins),
  /// so a burst of keystrokes costs about one conversion, and the last one's result is ready at the conversion
  /// key (identical to a direct conversion).
  @Test func speculationLatestWins() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let reading = "あしたのかいぎはごごさんじからにへんこうになりました"
    let context = "連絡です。"
    let scorer = try AIDictionaryScorer(dataManager: OssDataManager.create())
    let converter = try GenmaiConverter(
      directory: try #require(ModelPaths.modelDirectory), dictionary: GenmaiDictionary(scorer))
    let t0 = ContinuousClock.now
    let candidates = try await converter.convert(reading, context: context)
    let direct = candidates.map(\.text)
    let single = ContinuousClock.now - t0
    let busy0 = GenmaiConverter.busySeconds
    let u = Array(reading.unicodeScalars)
    for n in 1...u.count {
      a.prepare(reading: String(String.UnicodeScalarView(u[..<n])), context: context)
    }
    await a.waitForPreparation()
    let busy = GenmaiConverter.busySeconds - busy0
    let texts = try await a.convert(reading: reading, context: context, maxResults: 5)
    #expect(a.lastConvertSource == .ready)
    #expect(texts == Array(direct.prefix(5)))
    // 26 speculations were started; the stale ones stopped before (or within one step of) their work
    let (s, at) = single.components
    let singleSeconds = Double(s) + Double(at) / 1e18
    #expect(
      busy < singleSeconds * 4 + 0.2, "busy \(busy) s for \(u.count) keystrokes, one conversion \(singleSeconds) s")
  }

  /// The conversion key right after the last keystroke awaits the speculation already in flight for it.
  @Test func conversionKeyAwaitsTheSpeculationInFlight() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let reading = "らいしゅうのしゅっちょうのよていをおしえてください"
    a.prepare(reading: reading, context: "")
    let texts = try await a.convert(reading: reading, context: "", maxResults: 5)
    #expect(a.lastConvertSource == .awaited)
    #expect(texts.first == "来週の出張の予定を教えてください")
    // now cached
    #expect(try await a.convert(reading: reading, context: "", maxResults: 5) == texts)
    #expect(a.lastConvertSource == .ready)
  }

  @Test func cancelledConversionDoesNotHang() async throws {
    let a = SharedAugmenter.augmenter
    await a.waitUntilLoaded()
    let task = Task.detached {
      try await a.convert(reading: String(repeating: "あいうえおかきくけこ", count: 8), context: "", maxResults: 5)
    }
    task.cancel()
    _ = await task.result
    // The augmenter still works afterwards.
    let texts = try await a.convert(reading: "にほんごにゅうりょく", context: "", maxResults: 1)
    #expect(texts == ["日本語入力"])
  }

  @Test func disablingReleasesTheModel() async throws {
    let a = GenmaiAugmenter()
    a.configure(SharedAugmenter.settings)
    #expect(a.status == .loading)
    a.configure(AIConversionSettings(enabled: false))
    #expect(a.status == .disabled)
    await a.waitUntilLoaded()
    #expect(a.status == .disabled)
    await #expect(throws: (any Error).self) {
      _ = try await a.convert(reading: "あ", context: "", maxResults: 1)
    }
  }

  @Test func missingModelFails() async {
    let a = GenmaiAugmenter()
    a.configure(AIConversionSettings(enabled: true, modelDirectory: "/nonexistent/genmai"))
    await a.waitUntilLoaded()
    if case .failed = a.status {
    } else {
      Issue.record("expected .failed, got \(a.status)")
    }
  }
}

@MainActor
func sendRomaji(_ client: InProcessClient, _ romaji: String) {
  for c in romaji.unicodeScalars {
    var key = KeyEvent()
    key.keyCode = c.value
    key.mode = .hiragana
    _ = client.sendKey(key)
  }
}

@MainActor
func sendSpecial(_ client: InProcessClient, _ special: KeyEvent.SpecialKey) -> Output? {
  var key = KeyEvent()
  key.specialKey = special
  return client.sendKey(key)
}

extension GenmaiAugmenterTests {
  @MainActor
  @Test(.enabled(if: ModelPaths.ossDataAvailable))
  func reloadPicksUpNewlyInstalledModel() async throws {
    let source = try #require(ModelPaths.modelDirectory)
    try await SystemUtil.withTempUserProfile { _ in
      try await ConfigHandler.withScopedHandlerForTesting {
        let settings = AIConversionSettings(enabled: true)
        try settings.save()
        let directory = settings.resolvedModelDirectory
        let hook = AIConversionHook.makeGenmai()
        let backend = SessionHandlerBackend(aiHook: hook)
        let augmenter = try #require(hook.genmai)
        await augmenter.waitUntilLoaded()
        #expect(augmenter.status != .ready)
        try FileManager.default.createDirectory(
          at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: source)
        backend.handleToolCommand("reload")
        await augmenter.waitUntilLoaded()
        #expect(augmenter.status == .ready)
        let texts = try await augmenter.convert(reading: "にほんご", context: "", maxResults: 1)
        #expect(texts.first == "日本語")
      }
    }
  }

  /// At most one refresh for each composition before SPACE.
  @MainActor
  @Test(.enabled(if: ModelPaths.ossDataAvailable))
  func typingKeepsReadableSuggestionsAfterConversion() async throws {
    await SystemUtil.withTempUserProfile { _ in
      await ConfigHandler.withScopedHandlerForTesting {
        await CharacterFormManager.withScopedManagerForTesting {
          let hook = AIConversionHook.makeGenmai(settings: SharedAugmenter.settings)
          await hook.genmai?.waitUntilLoaded()
          let backend = SessionHandlerBackend(aiHook: hook)
          await hook.waitForReadingCheck()
          let client = InProcessClient.make(backend: backend)
          _ = sendSpecial(client, .on)
          var reading = ""
          for kana in "よろしくおねがいします" {
            reading.append(kana)
            var key = KeyEvent()
            key.keyString = String(kana)
            key.mode = .hiragana
            var result = client.sendKey(key)
            var refreshes = 0
            while let output = result {
              let top = output.candidateWindow.candidate.first?.value ?? ""
              #expect(!top.hasPrefix("四") && !top.hasPrefix("丁し"), "Reading: \(reading), top: \(top)")
              guard let update = hook.suggestionUpdate(), await update.value else { break }
              refreshes += 1
              guard refreshes == 1 else {
                Issue.record("Repeated refresh")
                break
              }
              var refresh = SessionCommand()
              refresh.type = .moveCursor
              refresh.cursorPosition = output.preedit.cursor
              result = client.sendCommand(refresh)
            }
            await hook.genmai?.waitForPreparation()
          }
          #expect(sendSpecial(client, .space)?.preedit.segment.map(\.value).joined() == "よろしくお願いします")
        }
      }
    }
  }

  @MainActor
  @Test(.enabled(if: ModelPaths.ossDataAvailable, "Data/genmai.data is missing"))
  func aiConversionInTheSessionLayer() async throws {
    await SharedAugmenter.augmenter.waitUntilLoaded()
    await SystemUtil.withTempUserProfile { _ in
      await ConfigHandler.withScopedHandlerForTesting {
        await CharacterFormManager.withScopedManagerForTesting {
          let hook = AIConversionHook(augmenter: SharedAugmenter.augmenter, settings: SharedAugmenter.settings)
          let backend = SessionHandlerBackend(aiHook: hook)
          let client = InProcessClient.make(backend: backend)
          var on = KeyEvent()
          on.specialKey = .on
          on.mode = .hiragana
          _ = client.sendKey(on)

          var space = KeyEvent()
          space.specialKey = .space
          sendRomaji(client, "hashiwowatarihajimeta")
          // like the input controller: the result in flight is awaited before SPACE is evaluated
          let converted = await hook.sendKey(space, via: client)
          #expect(converted?.preedit.segment.map(\.value).joined() == "橋を渡り始めた")
          #expect(hook.lastConversion?.texts.first == "橋を渡り始めた")
          #expect(sendSpecial(client, .enter)?.result.value == "橋を渡り始めた")

          // Symbols: the model reads the preedit form and Mozc's character form applies to its output.
          sendRomaji(client, "imadokoniiruno?")
          let question = await hook.sendKey(space, via: client)
          #expect(question?.preedit.segment.map(\.value).joined() == "今どこにいるの？")
          _ = sendSpecial(client, .escape)
          _ = sendSpecial(client, .escape)

          // Without AI: plain Mozc (the shared augmenter stays enabled for the other tests).
          let plain = InProcessClient.make(backend: SessionHandlerBackend())
          _ = plain.sendKey(on)
          sendRomaji(plain, "kisyanokisyagakisyadekisyasita")
          #expect(sendSpecial(plain, .space)?.preedit.segment.map(\.value).joined() == "記者の記者が記者で帰社した")
          await SharedAugmenter.augmenter.waitForPreparation()
        }
      }
    }
  }
}
