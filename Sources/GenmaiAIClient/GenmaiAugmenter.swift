// The genmai model as the IME's `ConversionAugmenter` (not part of Mozc).
//
// Speculative conversion keeps only the latest request and caches completed results.
import Foundation
import GenmaiAI
import GenmaiClient
import Synchronization

extension GenmaiDictionary {
  public init(_ scorer: AIDictionaryScorer) {
    self.init(candidates: scorer.candidates, boundaries: scorer.boundaries)
  }
}

public final class GenmaiAugmenter: ConversionAugmenter {
  /// Number of recent speculative results kept (backspace, retyping).
  static let maxCachedResults = 8

  struct State {
    var status: AIConversionStatus = .disabled
    var directory: URL?
    /// `AIModelStatus.identity` of the loaded weights: a model replaced by the installer is loaded again.
    var modelIdentity: String?
    var dictionaryUpdate: Task<Void, Never>?
    var generation = 0
    var loadTask: Task<Void, Never>?
    /// The latest speculative conversion of the whole composition.
    var speculation: Speculation?
    /// Finished speculative conversions, most recent last.
    var cache: [Cached] = []
    var lastSource: ConvertSource?

    mutating func cancelAll() {
      speculation?.cancel()
      speculation = nil
      cache = []
    }

    func cached(_ reading: String, _ context: String) -> [String]? {
      entry(reading, context)?.texts
    }

    func entry(_ reading: String, _ context: String) -> Cached? {
      cache.last { $0.reading == reading && $0.context == context }
    }
  }

  struct Speculation {
    var reading: String
    var context: String
    var task: Task<[String]?, Never>
    func cancel() { task.cancel() }
  }

  struct Cached {
    var reading: String
    var context: String
    var texts: [String]
    /// Model time of the conversion.
    var latency: Duration
  }

  /// Where the result of the last `convert` came from (diagnostics, evaluation).
  public enum ConvertSource: String, Sendable {
    /// The speculative conversion had already finished: no model work at the conversion key.
    case ready
    /// The speculative conversion of this reading was running and was awaited.
    case awaited
    /// Converted at the conversion key.
    case converted
    /// Not awaited (the key was evaluated without waiting) and not ready: Mozc's result was used (evaluation).
    case notReady = "not-ready"
  }

  public var lastConvertSource: ConvertSource? { state.withLock { $0.lastSource } }

  /// Candidates kept by a speculative conversion.
  static let speculationResults = 10

  private let state = Mutex(State())
  private let core = Core()

  public init() {}

  public var status: AIConversionStatus { state.withLock { $0.status } }

  public func configure(_ settings: AIConversionSettings) {
    let directory = settings.resolvedModelDirectory
    let identity = AIModelStatus.identity(directory)
    let core = self.core
    state.withLock { s in
      if !settings.enabled {
        guard s.status != .disabled else { return }
        s.generation += 1
        s.loadTask?.cancel()
        s.loadTask = nil
        s.cancelAll()
        s.status = .disabled
        s.directory = nil
        s.modelIdentity = nil
        Task.detached { await core.unload() }
        return
      }
      if s.directory == directory, s.modelIdentity == identity,
        s.status == .ready || s.status == .loading
      {
        return
      }
      s.generation += 1
      let generation = s.generation
      s.loadTask?.cancel()
      s.cancelAll()
      s.directory = directory
      s.modelIdentity = identity
      s.status = .loading
      s.loadTask = Task.detached { [weak self] in
        let result: AIConversionStatus
        do {
          try await core.load(directory: directory)
          result = .ready
        } catch {
          result = .failed("\(error)")
        }
        guard let self else { return }
        self.state.withLock { s in
          if s.generation == generation {
            s.status = result
          }
        }
      }
    }
  }

  /// Waits until a load started by `configure` has finished (tests, the self test, evaluation).
  public func waitUntilLoaded() async {
    let task = state.withLock { $0.loadTask }
    await task?.value
    let update = state.withLock { $0.dictionaryUpdate }
    await update?.value
  }

  /// Convert the whole composition in the background. Newer requests cancel stale work.
  public func prepare(reading: String, context: String) {
    state.withLock { s in
      guard s.status == .ready else { return }
      startSpeculation(&s, reading: reading, context: context)
    }
  }

  @discardableResult
  private func startSpeculation(_ s: inout State, reading: String, context: String) -> Task<[String]?, Never>? {
    let core = self.core
    let update = s.dictionaryUpdate
    // speculation of the whole composition
    if s.cached(reading, context) != nil {
      if let sp = s.speculation, sp.reading != reading || sp.context != context {
        sp.cancel()
      }
      return nil
    }
    if let sp = s.speculation, !sp.task.isCancelled, sp.reading == reading, sp.context == context {
      return sp.task
    }
    let previous = s.speculation
    previous?.cancel()
    let generation = s.generation
    let store: @Sendable ([String], Duration) -> Void = { [weak self] texts, latency in
      self?.state.withLock { s in
        guard !Task.isCancelled, s.generation == generation else { return }
        s.cache.removeAll { $0.reading == reading && $0.context == context }
        s.cache.append(Cached(reading: reading, context: context, texts: texts, latency: latency))
        if s.cache.count > GenmaiAugmenter.maxCachedResults {
          s.cache.removeFirst(s.cache.count - GenmaiAugmenter.maxCachedResults)
        }
      }
    }
    let task = Task.detached { () -> [String]? in
      // Serialize requests and check cancellation between model passes.
      _ = await previous?.task.value
      guard !Task.isCancelled else { return nil }
      await update?.value
      guard !Task.isCancelled else { return nil }
      let start = ContinuousClock.now
      guard
        let texts = try? await core.convert(
          reading: reading, context: context, maxResults: GenmaiAugmenter.speculationResults)
      else { return nil }
      store(texts, ContinuousClock.now - start)
      return texts
    }
    s.speculation = Speculation(reading: reading, context: context, task: task)
    return task
  }

  public func waitForPreparation() async {
    let task = state.withLock { $0.speculation?.task }
    _ = await task?.value
  }

  public func readyResult(reading: String, context: String, maxResults: Int) -> [String]? {
    state.withLock { s in
      guard s.status == .ready else { return nil }
      return s.cached(reading, context).map { Array($0.prefix(maxResults)) }
    }
  }

  public func resultUpdate(reading: String, context: String) -> Task<Bool, Never>? {
    state.withLock { s -> Task<Bool, Never>? in
      guard s.status == .ready, let sp = s.speculation, sp.reading == reading, sp.context == context else {
        return nil
      }
      guard s.entry(reading, context) == nil else { return nil }
      return Task.detached { await sp.task.value?.first != nil }
    }
  }

  public func resultInfo(reading: String, context: String) -> AIResultInfo? {
    state.withLock { s in s.entry(reading, context).map { AIResultInfo(latency: $0.latency) } }
  }

  public func setDictionary(_ advice: AIDictionaryLoad?) {
    updateDictionary { core in await core.setDictionary(advice?.value) }
  }

  public func invalidateDictionaryResults() {
    updateDictionary { core in await core.invalidateDictionaryResults() }
  }

  private func updateDictionary(_ change: @escaping @Sendable (Core) async -> Void) {
    let core = self.core
    state.withLock { s in
      let previous = s.dictionaryUpdate
      s.dictionaryUpdate = Task.detached {
        await previous?.value
        await change(core)
      }
      if s.status == .ready {
        s.generation += 1
        s.cancelAll()
      }
    }
  }

  public func convert(reading: String, context: String, maxResults: Int) async throws -> [String] {
    enum Plan {
      case cached([String])
      case await(Task<[String]?, Never>)
      case notReady
    }
    let plan: Plan = state.withLock { s in
      guard s.status == .ready else { return .notReady }
      if let texts = s.cached(reading, context) {
        s.lastSource = .ready
        return .cached(texts)
      }
      if let sp = s.speculation, !sp.task.isCancelled, sp.reading == reading, sp.context == context {
        s.lastSource = .awaited
        return .await(sp.task)
      }
      // Not prepared (e.g. the last keystroke's reading differs): convert now, through the same latest-wins
      // chain so that stale work is cancelled first.
      s.lastSource = .converted
      guard let task = startSpeculation(&s, reading: reading, context: context) else {
        return .cached(s.cached(reading, context) ?? [])
      }
      return .await(task)
    }
    switch plan {
    case .cached(let texts):
      return Array(texts.prefix(maxResults))
    case .await(let task):
      let texts = await withTaskCancellationHandler {
        await task.value
      } onCancel: {
        task.cancel()
      }
      if let texts {
        return Array(texts.prefix(maxResults))
      }
    case .notReady:
      break
    }
    // The speculation was cancelled (a newer composition) or failed: convert directly.
    try Task.checkCancellation()
    return try await core.convert(reading: reading, context: context, maxResults: maxResults)
  }

  /// The model owner.
  actor Core {
    private var converter: GenmaiConverter?
    private var advice: AIDictionaryScorer?

    func load(directory: URL) throws {
      converter = nil
      try Task.checkCancellation()
      converter = try GenmaiConverter(directory: directory, dictionary: advice.map(GenmaiDictionary.init))
    }

    func unload() { converter = nil }

    func convert(reading: String, context: String, maxResults: Int) async throws -> [String] {
      guard let converter, advice != nil else { throw CancellationError() }
      let result = try await converter.convert(reading, context: context)
      try Task.checkCancellation()
      return result.prefix(maxResults).map(\.text)
    }

    func setDictionary(_ advice: AIDictionaryScorer?) async {
      self.advice = advice
      await invalidateDictionaryResults()
    }

    func invalidateDictionaryResults() async {
      await converter?.setDictionary(advice.map(GenmaiDictionary.init))
    }
  }
}

extension AIConversionHook {
  /// The IME's hook: the genmai augmenter with the settings from `ai_conversion.json`.
  public static func makeGenmai(settings: AIConversionSettings = AIConversionSettings.load()) -> AIConversionHook {
    AIConversionHook(augmenter: GenmaiAugmenter(), settings: settings)
  }

  /// The genmai augmenter of a hook made by `makeGenmai`.
  public var genmai: GenmaiAugmenter? { augmenter as? GenmaiAugmenter }
}
