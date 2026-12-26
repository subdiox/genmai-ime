import Foundation

/// The 14M sorted keys and their weights stay in the same memory-mapped file.
struct LexicalTable {
  private let data: Data
  private let count: Int
  private let words: [String: UInt64]

  init(directory: URL, entries: Int) throws {
    data = try Data(contentsOf: directory.appending(path: "lex.bin"), options: .alwaysMapped)
    count = entries
    guard data.count == entries * 12 else { throw GenmaiError.badModel("lex.bin") }
    let list = try JSONDecoder().decode(
      [String].self, from: Data(contentsOf: directory.appending(path: "relwords.json")))
    guard !list.isEmpty, list.count < 32768 else { throw GenmaiError.badModel("relwords.json") }
    words = Dictionary(list.enumerated().map { ($1, UInt64($0 + 1)) }, uniquingKeysWith: { _, b in b })
  }

  func lookup(_ key: UInt64) -> Float {
    data.withUnsafeBytes { bytes in
      var lo = 0
      var hi = count
      while lo < hi {
        let mid = (lo + hi) / 2
        let value = bytes.loadUnaligned(fromByteOffset: mid * 8, as: UInt64.self)
        if value == key { return bytes.loadUnaligned(fromByteOffset: count * 8 + mid * 4, as: Float.self) }
        if value < key { lo = mid + 1 } else { hi = mid }
      }
      return 0
    }
  }

  /// The five most recent CJK or katakana pairs, at most four per run.
  static func tokens(_ text: String) -> [UInt64] {
    let runs = text.unicodeScalars.suffix(11).split { c in
      !(("一"..."龥").contains(c) || c == "々" || ("ァ"..."ー").contains(c))
    }
    var pairs: [UInt64] = []
    for run in runs.reversed() {
      let chars = run.map { UInt64($0.value) }
      if chars.count == 1 { pairs.append(chars[0]) }
      for i in stride(from: chars.count - 1, through: max(1, chars.count - 4), by: -1) {
        pairs.append((chars[i - 1] << 16) + chars[i])
      }
    }
    return Array((pairs + Array(repeating: 0, count: 5)).prefix(5))
  }

  func features(context: String, text: String, readingLength: Int, costDelta: Int, score: Float, prior: Float)
    -> [Float]
  {
    let ctx = Self.tokens(context)
    let first = Self.tokens(text)[0]
    let weights: [Float] = [1, 0.88, 0.75, 0.68, 0.6]
    func weighted(_ keys: [UInt64]) -> Float {
      zip(keys, weights).map { lookup($0) * $1 }.max() ?? 0
    }
    let chars = Array(text.unicodeScalars)
    func index(_ offset: Int) -> UInt64 {
      words[String(String.UnicodeScalarView(chars.dropFirst(offset).prefix(2)))] ?? 0
    }
    let j = index(0)
    let forward = j == 0 ? 0 : weighted(ctx.map { (j << 32) + $0 })
    let extra = j == 0 ? 0 : lookup(((j + 32768) << 32) + ctx[0])
    let reverse = weighted(
      ctx.map { value in
        guard value > 65535, let a = Unicode.Scalar(UInt32(value >> 16)),
          let b = Unicode.Scalar(UInt32(value & 65535))
        else { return 0 }
        return ((words[String(a) + String(b)] ?? 0) << 32) + first
      })
    let inner: [Float] = (1...4).map { i in
      lookup(chars.count > i + 1 ? (index(i) << 32) + ctx[0] : 0)
    }
    let word = lookup(WordKey.code(text))
    let phrase = (1...10).contains { n in
      let suffix = context.unicodeScalars.suffix(n)
      return suffix.count == n && lookup(WordKey.code(String(suffix) + text)) == 3
    }
    let length = min(1, max(0, Float(readingLength - 4) / 4))
    let cost = -Float(costDelta) / 500
    let kanji = chars.contains { ("一"..."龥").contains($0) }
    return [
      score, cost, -prior, kanji ? 0 : -1, forward, extra, word > 0 ? 1 : 0, word == 2 ? 1 : 0,
      word == 3 ? 1 : 0, phrase ? 1 : 0, length * cost, -length * prior, reverse, max(0, reverse - forward),
      inner.max() ?? 0, inner[0],
    ]
  }
}
