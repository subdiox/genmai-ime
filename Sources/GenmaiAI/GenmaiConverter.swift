import Foundation
import GenmaiClient
import Synchronization

public actor GenmaiConverter {
  /// Serializes the ranking work of all converters of the process (there may briefly be two, e.g. while a model is
  /// reloaded or in tests) and measures it; each operation is synchronous, so the lock is never held across a
  /// suspension point.
  static let workLock = Mutex(())

  /// Cumulative model time for session-eval diagnostics.
  private static let busy = Mutex(0.0)
  public static var busySeconds: Double { busy.withLock { $0 } }

  /// Runs `body` while holding `workLock` and adds its duration to `busySeconds`.
  static func measured<T>(_ body: () throws -> T) rethrows -> T {
    try workLock.withLock { _ in
      let start = ContinuousClock.now
      defer {
        let (s, a) = (ContinuousClock.now - start).components
        busy.withLock { $0 += Double(s) + Double(a) / 1e18 }
      }
      return try body()
    }
  }

  private let model: Hybrid
  public nonisolated let loadSeconds: Double

  public init(directory: URL, dictionary: AIDictionaryScorer?) throws {
    let start = Date()
    let engine = try Hybrid(directory, dictionary: dictionary)
    try engine.decoder.prepare()
    model = engine
    loadSeconds = Date().timeIntervalSince(start)
  }
  public func setDictionary(_ dictionary: AIDictionaryScorer?) { model.dictionary = dictionary }
  public func score(_ texts: [String], reading: String, context: String) throws -> [Float] {
    guard reading.unicodeScalars.count <= 19 else { throw GenmaiError.invalidInput }
    return try Self.measured { try model.evaluate(texts.map { model.ranker.vocabulary.pack(context, reading, $0) }) }
  }
  public func convert(_ reading: String, context: String = "") throws -> [GenmaiCandidate] {
    try Self.measured { try model.candidates(reading, context).map { GenmaiCandidate(text: $0.text, score: $0.score) } }
  }
}
