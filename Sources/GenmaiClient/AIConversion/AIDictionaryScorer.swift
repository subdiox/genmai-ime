// Dictionary paths for the v2 ranker, candidate merging and offline comparisons.
import Foundation
import GenmaiBase
import GenmaiCore
import Synchronization

public final class AIDictionaryScorer: Sendable {
  private let suffixDictionary: SuffixDictionary
  private let systemDictionary: SystemDictionary
  /// The user's words (the user dictionary, the words learned from commits): looked up with the system dictionary,
  /// and proposed like proper nouns.
  private let userDictionary: (any DictionaryInterface)?
  private let learnedWords: AILearnedWords?
  private let connector: Connector
  private let posMatcher: PosMatcher
  private let results = Mutex<[String: Int?]>([:])
  static let maxCachedResults = 4096
  /// The cost of a character without a dictionary token (about a word's cost: exp(-6) in Mozc's units).
  static let unknownCost = 3000
  /// The cost of a character without a dictionary token in `bestPath`: so high that the path takes dictionary words
  /// wherever they cover the reading (with `unknownCost` a run of kana as themselves beat 西神吉 for にしかんき).
  static let pathGapCost = 10000

  public init(
    dataManager: DataManager, userDictionary: (any DictionaryInterface)? = nil, learnedWords: AILearnedWords? = nil
  ) throws {
    let suffix = dataManager.getSuffixDictionaryData()
    suffixDictionary = SuffixDictionary(suffix.keyArray, suffix.valueArray, suffix.tokenArray)
    systemDictionary = try SystemDictionary.Builder(image: dataManager.getSystemDictionaryData()).build()
    self.userDictionary = userDictionary
    self.learnedWords = learnedWords
    connector = try Connector.create(dataManager.getConnectorData())
    posMatcher = PosMatcher(dataManager.getPosMatcherData())
  }

  /// The cost of producing `text` from `reading` (hiragana), nil if Mozc's dictionary cannot produce it.
  public func cost(_ text: String, reading: String) -> Int? {
    // the learned words change as the user commits: their generation is part of the key
    let cacheKey = "\(learnedWords?.generation ?? 0)\0" + reading + "\0" + text
    if let cached = results.withLock({ $0[cacheKey] }) {
      return cached
    }
    let c = compute(Array(text), reading: Array(reading))
    results.withLock { r in
      if r.count >= Self.maxCachedResults {
        r.removeAll(keepingCapacity: true)
      }
      r[cacheKey] = c
    }
    return c
  }

  /// Same lattice pruning as Genmai v2's Nbest. Preserve different right
  /// POS IDs for the same spelling until the end-of-sentence transition.
  public func candidates(_ reading: String) -> [(text: String, cost: Int)] {
    struct Path: Hashable {
      let rid: UInt16
      let text: String
    }
    let chars = Array(reading)
    guard !chars.isEmpty, chars.count <= 19 else { return [] }
    var table = Array(repeating: [Path: Int](), count: chars.count + 1)
    table[0][Path(rid: 0, text: "")] = 0
    for i in chars.indices {
      if Task.isCancelled { return [] }
      let previous = table[i].sorted {
        ($0.value, $0.key.rid, $0.key.text) < ($1.value, $1.key.rid, $1.key.text)
      }.prefix(24)
      var incoming: [UInt16: [(Int, String)]] = [:]
      func edge(_ length: Int, _ text: String, _ lid: UInt16, _ rid: UInt16, _ cost: Int) {
        guard length > 0, i + length <= chars.count, !text.isEmpty, !text.contains("\n") else { return }
        if incoming[lid] == nil {
          let paths = previous.map { path, cost in
            (cost + connector.getTransitionCost(path.rid, lid), path.text)
          }
          incoming[lid] = Array(paths.sorted { $0 < $1 }.prefix(9))
        }
        for (base, prefix) in incoming[lid] ?? [] {
          let path = Path(rid: rid, text: prefix + text)
          if base + cost < table[i + length][path, default: Int.max] { table[i + length][path] = base + cost }
        }
      }
      let rest = String(chars[i...])
      edges(rest, emit: edge)
    }
    var best: [String: Int] = [:]
    for (path, cost) in table[chars.count] {
      let total = cost + connector.getTransitionCost(path.rid, 0)
      best[path.text] = min(best[path.text] ?? Int.max, total)
    }
    return best.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.prefix(32).map { ($0.key, $0.value) }
  }

  package func transition(_ rid: UInt16, _ lid: UInt16) -> Int { connector.getTransitionCost(rid, lid) }
  package func edges(_ rest: String, emit edge: (Int, String, UInt16, UInt16, Int) -> Void) {
    guard !rest.isEmpty else { return }
    var words = lookupPrefix(rest)
    for length in 1...rest.count {
      let key = String(rest.prefix(length))
      let collector = Collector(user: false, exact: key)
      suffixDictionary.lookupPredictive(key, callback: collector)
      // If no suffix starts with this prefix, extending it cannot match.
      if !collector.sawPrefix { break }
      words += collector.words
    }
    for word in words {
      edge(word.keyLength, String(word.value), word.lid, word.rid, word.cost)
    }
    let literal = String(rest.prefix(1))
    var forms: Set<String> = [literal, Japanese.hiraganaToKatakana(literal)]
    let normalized = literal.precomposedStringWithCompatibilityMapping
    if normalized.unicodeScalars.count == 1 { forms.insert(normalized) }
    for form in forms {
      if let c = form.unicodeScalars.first, (33...126).contains(c.value), let wide = Unicode.Scalar(c.value + 0xfee0) {
        forms.insert(String(wide))
      }
      if form == " " { forms.insert("　") }
    }
    let noun = posMatcher.getGeneralNounId()
    for form in forms { edge(1, form, noun, noun, 7000) }
    let number = posMatcher.getNumberId()
    SpokenNumbers.enumerate(rest) { length, digits in
      let cost = 800 + 1650 * length
      edge(length, digits, number, number, cost)
      edge(
        length, String(digits.compactMap { $0.wholeNumberValue.map { Array("０１２３４５６７８９")[$0] } }), number, number,
        cost)
    }
  }
  public typealias DictionaryPath = (
    text: String, boundaries: [Int], properNouns: [(surface: String, key: String, start: Int, user: Bool)]
  )

  private struct PathCache {
    var revision = 0
    var entry: (reading: String, generation: Int, path: DictionaryPath)?
  }
  private let lastPath = Mutex(PathCache())

  /// Word ends in Unicode scalar offsets, for splitting a long composition.
  public func boundaries(_ reading: String) -> [Int] {
    guard let path = bestPath(reading) else { return [] }
    var offsets = [0]
    for character in reading { offsets.append((offsets.last ?? 0) + character.unicodeScalars.count) }
    return path.boundaries.map { offsets[$0] }
  }

  /// Word boundaries and the offline spelling rules share one query.
  /// Never publish a path computed across an invalidation.
  public func bestPath(_ reading: String) -> DictionaryPath? {
    let generation = learnedWords?.generation ?? 0
    let cached = lastPath.withLock { ($0.revision, $0.entry) }
    if let entry = cached.1, entry.reading == reading, entry.generation == generation {
      return entry.path
    }
    guard let path = computePath(reading) else { return nil }
    lastPath.withLock {
      if $0.revision == cached.0 { $0.entry = (reading, generation, path) }
    }
    return path
  }

  /// The cheapest path through the lattice, allowing literal gaps.
  private func computePath(_ reading: String) -> DictionaryPath? {
    let r = Array(reading)
    let m = r.count
    guard m > 0 else { return nil }
    struct Back {
      var from: Int
      var rid: UInt16
      var value: String
      var key: String
      var properNoun: Bool
      var user: Bool
    }
    // best[j]: right id of the last token → (cost, back pointer), for reading[..<j]
    var best = [[UInt16: (cost: Int, back: Back?)]](repeating: [:], count: m + 1)
    best[0] = [0: (0, nil)]
    for j in 0..<m {
      if Task.isCancelled { return nil }
      let states = best[j]
      guard !states.isEmpty else { continue }
      let words = lookupPrefix(String(r[j...]))
      func relax(_ to: Int, _ rid: UInt16, _ cost: Int, _ back: Back) {
        if let old = best[to][rid], old.cost <= cost { return }
        best[to][rid] = (cost, back)
      }
      // At this boundary, all tokens with the same left ID have the
      // same cheapest predecessor. Keep the first on ties, as in relax.
      var incoming: [UInt16: (cost: Int, rid: UInt16)] = [:]
      for w in words where w.keyLength > 0 && j + w.keyLength <= m {
        if incoming[w.lid] == nil {
          var winner: (cost: Int, rid: UInt16)?
          for (rid, c) in states {
            let cost = c.cost + connector.getTransitionCost(rid, w.lid)
            if cost < (winner?.cost ?? Int.max) { winner = (cost, rid) }
          }
          incoming[w.lid] = winner
        }
        guard let prev = incoming[w.lid] else { continue }
        let to = j + w.keyLength
        let cost = prev.cost + w.cost
        if let old = best[to][w.rid], old.cost <= cost { continue }
        let back = Back(
          from: j, rid: prev.rid, value: String(w.value), key: String(r[j..<to]),
          properNoun: w.user || posMatcher.isUniqueNoun(w.lid), user: w.user)
        best[to][w.rid] = (cost, back)
      }
      // a character no token covers, as itself (keeps the right id: a gap, not a word)
      for (rid, c) in states {
        relax(
          j + 1, rid, c.cost + Self.pathGapCost,
          Back(from: j, rid: rid, value: String(r[j]), key: String(r[j]), properNoun: false, user: false))
      }
    }
    guard
      let end = best[m].min(by: {
        $0.value.cost + connector.getTransitionCost($0.key, 0) < $1.value.cost + connector.getTransitionCost($1.key, 0)
      })
    else {
      return nil
    }
    var pieces: [Back] = []
    var j = m
    var rid = end.key
    while j > 0, let back = best[j][rid]?.back {
      pieces.append(back)
      j = back.from
      rid = back.rid
    }
    pieces.reverse()
    return (
      pieces.map(\.value).joined(), pieces.map { $0.from + $0.key.count },
      pieces.filter(\.properNoun).map { (surface: $0.value, key: $0.key, start: $0.from, user: $0.user) }
    )
  }

  /// Resolve exact katakana transliterations of dictionary initialisms
  /// and spoken product codes. Keep other parts of the model's text.
  private func restoreInitialisms(_ top: String, reading: String) -> String? {
    let runs = top.split { !($0 >= "ァ" && $0 <= "ヺ" || $0 == "ー") }
    guard runs.contains(where: { $0.count >= 3 }) else { return nil }
    var result = ""
    var start = top.startIndex
    for run in runs where run.count >= 3 {
      let key = Japanese.katakanaToHiragana(run)
      guard reading.contains(key) else { continue }
      let words = lookupPrefix(key)
      if words.contains(where: { $0.user && $0.keyLength == key.count }) { continue }
      var replacement: String?
      if let name = bestPath(key)?.text, Self.isInitialism(name),
        words.contains(where: {
          String($0.value) == name && $0.keyLength == key.count && posMatcher.isUniqueNoun($0.lid)
        })
      {
        replacement = name
      } else if let digit = Self.spokenDigits.firstIndex(where: { key.hasSuffix($0) }) {
        let prefix = String(key.dropLast(Self.spokenDigits[digit].count))
        // Require a dictionary abbreviation whose individual letters are
        // actually pronounced in the input. Do not turn loanwords into codes.
        for word in words where word.keyLength == prefix.count {
          let letters = String(word.value)
          guard Self.isInitialism(letters), letters.map({ Self.letterReadings[$0] ?? "" }).joined() == prefix else {
            continue
          }
          replacement = letters + String(digit)
          break
        }
      }
      if let replacement {
        result += top[start..<run.startIndex] + replacement
        start = run.endIndex
      }
    }
    guard start != top.startIndex else { return nil }
    return result + top[start...]
  }

  private static func isInitialism(_ text: String) -> Bool {
    text.utf8.count >= 2 && text.utf8.allSatisfy { (65...90).contains($0) }
  }
  private static let spokenDigits = ["ぜろ", "わん", "つー", "すりー", "ふぉー", "ふぁいぶ", "しっくす", "せぶん", "えいと", "ないん"]
  private static let letterReadings = Dictionary(
    uniqueKeysWithValues: zip(
      "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
      [
        "えー", "びー", "しー", "でぃー", "いー", "えふ", "じー", "えいち", "あい", "じぇー", "けー", "える", "えむ", "えぬ", "おー", "ぴー", "きゅー", "あーる",
        "えす", "てぃー", "ゆー", "ぶい", "だぶりゅー", "えっくす", "わい", "ぜっと",
      ]))

  public func preferredSpelling(reading: String, over top: String, context: String) -> String? {
    // A neutral suru ending alone gives no evidence for switching homophones.
    // Require two complete dictionary entries and identical inflection.
    if context.allSatisfy({ $0.isWhitespace }), top.prefix(2).allSatisfy(AIReadingChecker.isKanji) {
      let ending = String(top.dropFirst(2))
      if ["する", "した", "したら", "するとしたら", "するとすれば", "します"].contains(ending),
        reading.hasSuffix(ending), let path = bestPath(reading), path.text != top,
        path.text.dropFirst(2) == ending, path.text.prefix(2).allSatisfy(AIReadingChecker.isKanji)
      {
        let stem = String(reading.dropLast(ending.count))
        let words = lookupPrefix(stem).filter { $0.keyLength == stem.unicodeScalars.count }
        if words.contains(where: { $0.value == Array(top.prefix(2)) }),
          words.contains(where: { $0.value == Array(path.text.prefix(2)) })
        {
          return path.text
        }
      }
    }
    if let word = preferredHeadword(reading: reading, over: top) { return word }
    if let word = prefixedNoun(reading: reading, top: top, context: context) { return word }
    if context.last?.isLetter == true, let first = top.first, first.wholeNumberValue != nil, let kana = reading.first,
      top.count >= 3, let path = bestPath(reading), path.text.first == kana,
      path.text.dropFirst() == top.dropFirst(), path.text != top,
      lookupPrefix(reading).contains(where: { $0.keyLength == 1 && "にしごと".contains(kana) && $0.value == [kana] })
    {
      return path.text
    }
    return restoreInitialisms(top, reading: reading)
  }

  /// A sentence-initial particle can win the path search even when the
  /// dictionary has a complete prefixed noun. Only repair the first character
  /// when both paths agree on the stem and the dictionary confirms its reading.
  private func prefixedNoun(reading: String, top: String, context: String) -> String? {
    guard let kana = reading.first, let first = top.first,
      first == kana ? context.isEmpty : AIReadingChecker.isKanji(first),
      let path = bestPath(reading), path.text.first != first || first == kana,
      !path.properNouns.contains(where: { $0.user })
    else { return nil }
    let entries = lookupPrefix(reading)
    guard
      !entries.contains(where: {
        $0.user || ($0.keyLength == 1 && $0.value == [kana] && posMatcher.isNounPrefix($0.lid))
      }),
      entries.contains(where: { $0.keyLength == 1 && $0.value == [kana] && posMatcher.isFunctional($0.lid) })
    else { return nil }
    let compounds = entries.filter {
      $0.keyLength > 1 && $0.value.count >= 3 && posMatcher.isNounPrefix($0.lid) && posMatcher.isContentNoun($0.rid)
        && $0.value.first != first && (path.text.first == kana || path.text.first == $0.value.first)
        && top.dropFirst().starts(with: $0.value.dropFirst())
        && path.text.dropFirst().starts(with: $0.value.dropFirst())
    }
    guard let word = compounds.min(by: { $0.cost < $1.cost }),
      !entries.contains(where: { $0.keyLength >= word.keyLength && top.hasPrefix(String($0.value)) }),
      entries.contains(where: { $0.keyLength == 1 && $0.value == [word.value[0]] && posMatcher.isNounPrefix($0.lid) }),
      lookupPrefix(String(reading.dropFirst())).contains(where: {
        $0.keyLength == word.keyLength - 1 && $0.value.elementsEqual(word.value.dropFirst())
      })
    else { return nil }
    return String(word.value[0]) + top.dropFirst()
  }

  /// A long headword on the cheapest path is strong evidence against a
  /// phonetic spelling assembled from unrelated fragments. Preserve genuine
  /// whole-word alternatives and readings containing personal vocabulary.
  public func preferredHeadword(reading: String, over top: String) -> String? {
    let length = reading.count
    guard length >= 4 else { return nil }
    let full = lookupPrefix(reading).filter { $0.keyLength == length }
    guard !full.contains(where: { $0.user || String($0.value) == top }),
      full.contains(where: { $0.value.count >= 4 && $0.value.contains(where: AIReadingChecker.isKanji) }),
      let path = bestPath(reading), !path.properNouns.contains(where: { $0.user }),
      full.contains(where: {
        $0.value.count >= 4 && $0.value.contains(where: AIReadingChecker.isKanji) && String($0.value) == path.text
      })
    else { return nil }
    return path.text
  }

  /// The text without its kanji ("西換気に行って" → "に って" without the space).
  static func kanaSkeleton(_ text: String) -> String {
    String(text.filter { !AIReadingChecker.isKanji($0) })
  }

  /// The lexicon used for speculative sentence prefixes can change between keystrokes.
  package var generation: Int { learnedWords?.generation ?? 0 }

  /// Drops the cached costs (the user dictionary changed).
  public func clearCache() {
    results.withLock { $0.removeAll() }
    lastPath.withLock {
      $0.entry = nil
      $0.revision &+= 1
    }
  }

  private struct Word {
    let keyLength: Int
    let value: [Character]
    let lid: UInt16
    let rid: UInt16
    let cost: Int
    let user: Bool
  }

  /// The words of the system dictionary and the user's words whose reading is a prefix of `key`.
  private func lookupPrefix(_ key: String) -> [Word] {
    let collector = Collector(user: false)
    systemDictionary.lookupPrefix(key, callback: collector)
    var words = collector.words
    for dictionary in [userDictionary, learnedWords].compactMap({ $0 }) {
      let user = Collector(user: true)
      dictionary.lookupPrefix(key, callback: user)
      words += user.words.filter { w in !words.contains { $0.value == w.value && $0.keyLength == w.keyLength } }
    }
    return words
  }

  private final class Collector: DictionaryCallback {
    let user: Bool
    var words: [Word] = []
    let exact: String?
    var sawPrefix = false
    init(user: Bool, exact: String? = nil) {
      self.user = user
      self.exact = exact
    }
    func onKey(_ key: String) -> DictionaryCallbackResult {
      sawPrefix = true
      if let exact, exact != key { return .traverseDone }
      return .traverseContinue
    }
    func onActualKey(_ key: String, _ actualKey: String, _ numExpanded: Int) -> DictionaryCallbackResult {
      .traverseContinue
    }
    func onToken(_ key: String, _ expandedKey: String, _ token: Token) -> DictionaryCallbackResult {
      guard token.attributes & Token.Attribute.spellingCorrection == 0 else { return .traverseContinue }
      words.append(
        Word(
          keyLength: token.key.count, value: Array(token.value), lid: token.lid, rid: token.rid, cost: token.cost,
          user: user))
      return .traverseContinue
    }
    func isKanaModifierInsensitiveConversion() -> Bool { false }
  }

  /// Cost of producing exactly this surface, used when merging proper names.
  private func compute(_ t: [Character], reading r: [Character]) -> Int? {
    let n = t.count
    let m = r.count
    guard n > 0, m > 0 else { return nil }
    var best = [[UInt16: Int]](repeating: [:], count: (n + 1) * (m + 1))
    best[0] = [0: 0]
    var words: [Int: [Word]] = [:]
    func wordsAt(_ j: Int) -> [Word] {
      if let w = words[j] { return w }
      let found = lookupPrefix(String(r[j...]))
      words[j] = found
      return found
    }
    func relax(_ i: Int, _ j: Int, _ rid: UInt16, _ cost: Int) {
      let k = i * (m + 1) + j
      if let old = best[k][rid], old <= cost { return }
      best[k][rid] = cost
    }
    for i in 0..<n {
      for j in 0..<m {
        let k = i * (m + 1) + j
        let states = best[k]
        guard !states.isEmpty else { continue }
        for w in wordsAt(j)
        where !w.value.isEmpty && i + w.value.count <= n
          && t[i..<(i + w.value.count)].elementsEqual(w.value)
        {
          for (rid, c) in states {
            relax(
              i + w.value.count, j + w.keyLength, w.rid, c + connector.getTransitionCost(rid, w.lid) + w.cost)
          }
        }
        // a character read as itself (katakana as hiragana); digits / Latin runs as 1...8 reading characters
        let ch = t[i]
        if Self.hiragana(ch) == r[j] {
          for (rid, c) in states { relax(i + 1, j + 1, rid, c + Self.unknownCost) }
        } else if ch.isNumber || (ch.isLetter && ch.isASCII) {
          for l in 1...8 where j + l <= m {
            for (rid, c) in states { relax(i + 1, j + l, rid, c + Self.unknownCost) }
          }
        }
      }
    }
    let endK = n * (m + 1) + m
    return best[endK].map { $0.value + connector.getTransitionCost($0.key, 0) }.min()
  }

  /// Katakana → hiragana (other characters unchanged).
  static func hiragana(_ c: Character) -> Character {
    guard c.unicodeScalars.count == 1, let u = c.unicodeScalars.first, (0x30A1...0x30F6).contains(u.value),
      let h = Unicode.Scalar(u.value - 0x60)
    else { return c }
    return Character(h)
  }
}
