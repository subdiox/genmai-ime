import Foundation

public struct GenmaiCandidate: Sendable, Hashable {
  public let text: String
  /// Ranking score, comparable within a single round.
  public let score: Double
  public init(text: String, score: Double) {
    self.text = text
    self.score = score
  }
}

public enum GenmaiError: Error {
  case badModel(String)
  case invalidInput
}

struct PackedInput {
  let ids: [Int32]
  let boundary: Int
}

struct CharacterVocabulary {
  private let map: CompactMap
  init(directory: URL) throws {
    map = try CompactMap(directory.appending(path: "vocab.bin"))
  }
  func pack(_ context: String, _ reading: String, _ text: String) -> PackedInput {
    var tokens: [Int32] = [2]
    tokens += context.unicodeScalars.suffix(24).map { Int32(map.id($0) ?? 1) }
    let boundary = tokens.count
    tokens += text.unicodeScalars.prefix(18).map { Int32(map.id($0) ?? 1) }
    tokens.append(3)
    tokens += reading.unicodeScalars.prefix(19).map { Int32(map.id($0) ?? 1) }
    tokens.append(3)
    return PackedInput(ids: tokens, boundary: boundary)
  }
}
