import Foundation

// Sorted little-endian pairs of Unicode scalars with a 16-bit identifier.
struct CompactMap {
  private let data: Data
  init(_ url: URL) throws {
    data = try Data(contentsOf: url, options: .alwaysMapped)
    guard !data.isEmpty, data.count % 8 == 0 else { throw GenmaiError.badModel(url.lastPathComponent) }
  }
  func id(_ first: Unicode.Scalar, _ second: Unicode.Scalar? = nil) -> UInt64? {
    let key = UInt64(first.value) << 21 | UInt64(second?.value ?? 0)
    return data.withUnsafeBytes { raw in
      let a = raw.bindMemory(to: UInt64.self)
      var lo = 0
      var hi = a.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if a[mid] >> 16 <= key { lo = mid + 1 } else { hi = mid }
      }
      guard lo > 0, a[lo - 1] >> 16 == key else { return nil }
      return a[lo - 1] & 65535
    }
  }
  subscript(_ text: String) -> UInt64? {
    var it = text.unicodeScalars.makeIterator()
    guard let first = it.next() else { return nil }
    let second = it.next()
    guard it.next() == nil else { return nil }
    return id(first, second)
  }
}
package struct LexicalTable {
  private let lexicon: CompactLexicon
  private let words: CompactMap
  init(directory: URL) throws {
    lexicon = try CompactLexicon(directory)
    words = try CompactMap(directory.appending(path: "relwords.bin"))
  }
  package func contains(_ text: String) -> Bool { lookup(WordKey.code(text)) > 0 }
  func lookup(_ key: UInt64) -> Float { lexicon.lookup(key) }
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
