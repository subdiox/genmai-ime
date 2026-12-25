// The source of AI conversion results (not part of Mozc). GenmaiAIClient's `GenmaiAugmenter` implements it with
// the genmai model; tests use fakes. Everything Mozc-specific (when to ask, how long to wait, how the result is
// merged into Mozc's segments) lives in `AIConversionHook` / `AIConversionAligner`, so an augmenter only maps a
// reading and a left context to whole-sentence conversions.

import Foundation

public enum AIConversionStatus: Equatable, Sendable {
  /// Disabled in the settings (nothing is loaded).
  case disabled
  /// The model is being loaded / warmed up.
  case loading
  case ready
  /// Loading failed (e.g. the model files are missing).
  case failed(String)
}

/// All methods but `convert` are called from the main actor (inside `SessionHandler.evalCommand`) and must
/// return quickly; the model work runs elsewhere (`convert` is awaited from a detached task, before the
/// conversion key is evaluated).
public protocol ConversionAugmenter: AnyObject, Sendable {
  /// Applies the settings: starts loading the model when enabled, releases it when disabled.
  func configure(_ settings: AIConversionSettings)

  var status: AIConversionStatus { get }

  /// The composition changed to `reading` (hiragana, possibly incomplete): pre-convert what is final in the
  /// background. Fire and forget; a newer call supersedes an older one.
  func prepare(reading: String, context: String)

  /// Whole-sentence conversions of `reading` after `context` (left context), best first, at most `maxResults`.
  /// Must honor task cancellation. A result it computes (or awaits) must afterwards be returned by
  /// `readyResult` for the same reading and context.
  func convert(reading: String, context: String, maxResults: Int) async throws -> [String]

  /// The finished conversion of exactly `reading` after `context`, if there is one (from `prepare`'s
  /// speculation or an earlier `convert`), without waiting: called on the conversion key.
  func readyResult(reading: String, context: String, maxResults: Int) -> [String]?

  /// Pending conversion for this composition. The client keeps the list hidden
  /// until completion, then refreshes on success or shows dictionary suggestions.
  func resultUpdate(reading: String, context: String) -> Task<Bool, Never>?

  /// Diagnostics of the ready result for `reading` / `context` (debug log), if any.
  func resultInfo(reading: String, context: String) -> AIResultInfo?

  /// The dictionary's say in each result before it is stored or returned; nil: the model's candidates in its order
  /// (`AIConversionHook` sets one built on `AIDictionaryScorer`).
  func setDictionaryAdvice(_ advice: AIDictionaryAdvice?)
  func invalidateDictionaryResults()
}

/// What the dictionary adds to an AI result.
public struct AIDictionaryAdvice: Sendable {
  public var lattice: @Sendable (String) -> [[(end: Int, text: String)]]?
  /// Surface forms on the best dictionary path, in reading order.
  public var properNouns: @Sendable (String) -> [String]
  /// Best dictionary conversion for speculative verification.
  public var draft: @Sendable (String) -> String?
  /// Whole-reading lexical evidence after contextual ranking.
  public var preferredSpelling: @Sendable (String, String, String) -> String?
  /// Texts the model is to score and add to its candidates.
  public var propose: @Sendable (_ reading: String, _ texts: [String]) -> [String]
  /// Reorders the candidates: (texts, the model's log-probs, reading, the proposed texts) → texts.
  public var rerank:
    @Sendable (_ texts: [String], _ scores: [Double], _ reading: String, _ proposals: [String]) -> [String]

  public init(
    lattice: @escaping @Sendable (String) -> [[(end: Int, text: String)]]? = { _ in nil },
    properNouns: @escaping @Sendable (String) -> [String] = { _ in [] },
    draft: @escaping @Sendable (String) -> String? = { _ in nil },
    preferredSpelling: @escaping @Sendable (String, String, String) -> String? = { _, _, _ in nil },
    propose: @escaping @Sendable (_ reading: String, _ texts: [String]) -> [String],
    rerank:
      @escaping @Sendable (_ texts: [String], _ scores: [Double], _ reading: String, _ proposals: [String]) -> [String]
  ) {
    self.lattice = lattice
    self.properNouns = properNouns
    self.draft = draft
    self.preferredSpelling = preferredSpelling
    self.propose = propose
    self.rerank = rerank
  }
}

/// Diagnostics of a finished AI result.
public struct AIResultInfo: Equatable, Sendable {
  /// Model time of the conversion that produced the result.
  public var latency: Duration?

  public init(latency: Duration?) {
    self.latency = latency
  }
}

extension ConversionAugmenter {
  public func invalidateDictionaryResults() {}
  public var isReady: Bool { status == .ready }
}
