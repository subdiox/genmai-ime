// Numeric paths in the Genmai v2 training dictionary. A prefix can have
// several parses, so a single longest-match number decode is insufficient.
enum SpokenNumbers {
  private static let units = [
    "いち": 1, "いっ": 1, "に": 2, "さん": 3, "よん": 4, "し": 4, "よ": 4, "ご": 5,
    "ろく": 6, "ろっ": 6, "なな": 7, "しち": 7, "はち": 8, "はっ": 8, "きゅう": 9, "く": 9,
  ]
  private static let small = [
    (1000, ["せん", "ぜん"]), (100, ["ひゃく", "びゃく", "ぴゃく", "ひゃっ", "びゃっ", "ぴゃっ"]), (10, ["じゅう", "じゅっ", "じっ"]),
  ]
  private static let large = [(1_000_000_000_000, "ちょう"), (100_000_000, "おく"), (10_000, "まん")]

  static func enumerate(_ reading: String, emit: (Int, String) -> Void) {
    func parse(_ rest: Substring, _ accumulated: Int, _ level: Int, _ group: Int, _ digit: Int) {
      func accept(_ tail: Substring, _ value: Int, _ next: Int) {
        emit(reading.count - tail.count, String(accumulated + value))
        for i in large.indices.dropFirst(level) {
          let (scale, name) = large[i]
          if tail.hasPrefix(name) {
            let suffix = tail.dropFirst(name.count)
            let sum = accumulated + value * scale
            emit(reading.count - suffix.count, String(sum))
            parse(suffix, sum, i + 1, 0, 0)
          }
        }
        if next < 4 { parse(tail, accumulated, level, value, next) }
      }
      var heads: [(Substring, Int)] = [(rest, 1)]
      for (name, n) in units where rest.hasPrefix(name) {
        let tail = rest.dropFirst(name.count)
        heads.append((tail, n))
        accept(tail, group + n, 4)
      }
      for i in small.indices.dropFirst(digit) {
        let (scale, names) = small[i]
        for (tail, n) in heads {
          for name in names where tail.hasPrefix(name) {
            accept(tail.dropFirst(name.count), group + n * scale, i + 1)
          }
        }
      }
    }
    parse(reading[...], 0, 0, 0, 0)
    if reading.hasPrefix("ぜろ") || reading.hasPrefix("れい") { emit(2, "0") }
  }
}
