import Foundation
import Synchronization

/// The IME supplies live dictionary lookups, including user and learned entries.
public struct GenmaiDictionary: Sendable {
  let candidates: @Sendable (String) -> [(text: String, cost: Int)]
  let boundaries: @Sendable (String) -> [Int]

  public init(
    candidates: @escaping @Sendable (String) -> [(text: String, cost: Int)],
    boundaries: @escaping @Sendable (String) -> [Int]
  ) {
    self.candidates = candidates
    self.boundaries = boundaries
  }
}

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

  private let model: GenmaiCoreMLModel
  public nonisolated let loadSeconds: Double
  private var dictionary: GenmaiDictionary?
  private var cache: [(reading: String, context: String, results: [GenmaiCandidate])] = []

  public init(directory: URL, dictionary: GenmaiDictionary?) throws {
    let start = Date()
    model = try GenmaiCoreMLModel(directory: directory)
    loadSeconds = Date().timeIntervalSince(start)
    self.dictionary = dictionary
  }

  public func setDictionary(_ dictionary: GenmaiDictionary?) {
    self.dictionary = dictionary
    cache.removeAll()
  }

  public func score(_ texts: [String], reading: String, context: String) throws -> [Float] {
    guard reading.unicodeScalars.count <= 19 else { throw GenmaiError.invalidInput }
    return try Self.measured { try model.raw(texts, reading: reading, context: context) }
  }

  /// Keep dictionary words intact whenever they fit. Punctuation and
  /// sentence particles are preferred to a hard cut at the 19th scalar.
  static func split(_ reading: String, boundaries: [Int] = []) -> [String] {
    let chars = Array(reading.unicodeScalars)
    let ends = Set(boundaries)
    var start = 0
    var result: [String] = []
    while start < chars.count {
      var end = min(chars.count, start + 19)
      if end < chars.count {
        let positions = (start + 1...end).reversed()
        let punctuation = positions.first { "、。！？,.!?".unicodeScalars.contains(chars[$0 - 1]) }
        let particle = positions.first {
          $0 - start >= 11 && ends.contains($0) && ends.contains($0 - 1)
            && "をはがにでとへも".unicodeScalars.contains(chars[$0 - 1])
        }
        end = punctuation ?? particle ?? positions.first { ends.contains($0) } ?? end
      }
      result.append(String(String.UnicodeScalarView(chars[start..<end])))
      start = end
    }
    return result
  }

  public func convert(_ reading: String, context: String = "") throws -> [GenmaiCandidate] {
    let normalized = String(
      String.UnicodeScalarView(
        reading.unicodeScalars.map { c in
          ("ァ"..."ヶ").contains(c) ? Unicode.Scalar(c.value - 96) ?? c : c
        }))
    guard let dictionary else { throw GenmaiError.badModel("dictionary unavailable") }
    let ends = normalized.unicodeScalars.count > 19 ? dictionary.boundaries(normalized) : []
    let chunks = Self.split(normalized, boundaries: ends)
    var prefix = ""
    var left = String(context.unicodeScalars.suffix(24))
    for (i, part) in chunks.enumerated() {
      try Task.checkCancellation()
      let results: [GenmaiCandidate]
      if let hit = cache.last(where: { $0.reading == part && $0.context == left }) {
        results = hit.results
      } else {
        results = try Self.measured {
          try model.rank(Array(dictionary.candidates(part).prefix(32)), reading: part, context: left)
        }
        guard !results.isEmpty else { return [] }
        cache.append((part, left, results))
        if cache.count > 24 { cache.removeFirst() }
      }
      if i == chunks.count - 1 {
        return results.map { GenmaiCandidate(text: prefix + $0.text, score: $0.score) }
      }
      prefix += results[0].text
      left = String((left + results[0].text).unicodeScalars.suffix(24))
    }
    return []
  }
}
