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

struct RankConfig: Decodable {
  let format: String
  let version: String
  let entries: Int
  let shortlist: [Float]
  let combine: [Float]

  init(directory: URL) throws {
    self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(path: "genmai_coreml.json")))
    guard format == "genmai-bert-2", version.hasPrefix("2."), (1...100_000_000).contains(entries),
      shortlist.count == 16, combine.count == 24
    else { throw GenmaiError.badModel("genmai_coreml.json") }
  }
}

struct PackedInput {
  let ids: [Int32]
  let boundary: Int
}

struct CharacterVocabulary {
  let ids: [Unicode.Scalar: Int32]

  init(directory: URL) throws {
    let lines = try String(contentsOf: directory.appending(path: "vocab.txt"), encoding: .utf8)
      .split(whereSeparator: \.isNewline)
    guard lines.count >= 6930, lines.prefix(4).elementsEqual(["[PAD]", "[UNK]", "[CLS]", "[SEP]"])
    else { throw GenmaiError.badModel("vocab.txt") }
    var ids: [Unicode.Scalar: Int32] = [:]
    for (i, line) in lines.prefix(6930).enumerated() where line.unicodeScalars.count == 1 {
      if let c = line.unicodeScalars.first { ids[c] = Int32(i) }
    }
    self.ids = ids
  }

  func pack(_ context: String, _ reading: String, _ text: String) -> PackedInput {
    var tokens: [Int32] = [2]
    tokens += context.unicodeScalars.suffix(24).map { ids[$0] ?? 1 }
    let boundary = tokens.count
    tokens += text.unicodeScalars.prefix(18).map { ids[$0] ?? 1 }
    tokens.append(3)
    tokens += reading.unicodeScalars.prefix(19).map { ids[$0] ?? 1 }
    tokens.append(3)
    return PackedInput(ids: tokens, boundary: boundary)
  }
}
