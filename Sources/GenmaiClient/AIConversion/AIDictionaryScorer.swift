// Scores AI candidates with Mozc's dictionary and connection costs (not part of Mozc).
//
// The genmai model does not know rare proper nouns and invents a plausible spelling (西神吉 → 西換気, 日下部町 →
// 草壁町), often with the right one further down its n-best list. Mozc's dictionary knows them: a word it has for the
// whole reading is one cheap token, an invented spelling needs several words or none. `cost(_:reading:)` is the
// cost of the cheapest path through Mozc's lattice that produces exactly the text (system dictionary tokens +
// connection costs, like the converter's Viterbi search but constrained to the text); `rerank` adds it to the
// model's score to choose among candidates that differ only in kanji, so that a better dictionary also improves the
// AI conversion.
//
// Characters no dictionary token covers are read as themselves (kana, symbols) or as a wildcard (digits, Latin), at
// `unknownCost` per character; a kanji without a token makes the text unreachable (nil).
//
// The model often writes a proper noun it does not know in kana (莇平 → アザミヒラ) or with other kanji, and then the
// right spelling is not among its candidates at all. `propose` offers the dictionary's: the cheapest path through
// the lattice (`bestPath`, Mozc's conversion without its rewriters) and the AI's top with the path's proper nouns
// put in for their kana; the augmenter scores them with the model and `rerank` weighs them like the AI's candidates.

import Foundation
import GenmaiBase
import GenmaiCore
import Synchronization

public final class AIDictionaryScorer: Sendable {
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
  /// Mozc costs are -500 × ln(probability).
  public static let costPerNat = 500.0

  public init(
    dataManager: DataManager, userDictionary: (any DictionaryInterface)? = nil, learnedWords: AILearnedWords? = nil
  ) throws {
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
    let c = compute(Array(text), reading: Array(reading))?.cost
    results.withLock { r in
      if r.count >= Self.maxCachedResults {
        r.removeAll(keepingCapacity: true)
      }
      r[cacheKey] = c
    }
    return c
  }

  /// `texts` (best first, `scores`: the model's log-probs) with the top replaced by the best candidate by model score
  /// + weight × (-cost / 500), in two rounds:
  /// 1. among the texts that spell the kana and symbols of the top the same way, with `weight` (they differ only in
  ///    kanji: 西換気 / 西神吉, not 晩ご飯 / 晩ごはん, whose choice is a matter of style the model knows better);
  /// 2. that one against the texts of `proposals` (`propose`'s, scored by the model), whatever their kana, with
  ///    `proposalWeight` (default `weight`).
  /// A text Mozc cannot produce (a kanji reading missing from the dictionary, rendaku: 試合 = じあい) counts as the
  /// cheapest producible one of its round, i.e. the dictionary has no say. The other texts keep their order.
  public func rerank(
    _ texts: [String], scores: [Double], reading: String, weight: Double, proposals: [String] = [],
    proposalWeight: Double? = nil
  ) -> [String] {
    guard texts.count > 1, texts.count == scores.count, let top = texts.first else { return texts }
    let skeleton = Self.kanaSkeleton(top)
    var best = choose(
      texts.indices.filter { $0 == 0 || Self.kanaSkeleton(texts[$0]) == skeleton }, texts, scores, reading, weight)
    let proposed = texts.indices.filter { $0 != best && proposals.contains(texts[$0]) }
    if !proposed.isEmpty {
      best = choose([best] + proposed, texts, scores, reading, proposalWeight ?? weight)
    }
    guard best != 0 else { return texts }
    return [texts[best]] + texts.enumerated().filter { $0.offset != best }.map(\.element)
  }

  /// The index among `indices` (the first: the incumbent) of the best model score + weight × (-cost / 500).
  private func choose(_ indices: [Int], _ texts: [String], _ scores: [Double], _ reading: String, _ weight: Double)
    -> Int
  {
    guard weight > 0, indices.count > 1 else { return indices[0] }
    let costs = indices.map { cost(texts[$0], reading: reading) }
    guard let cheapest = costs.compactMap({ $0 }).min() else { return indices[0] }
    var best = indices[0]
    var bestScore = -Double.infinity
    for (k, i) in indices.enumerated() {
      let combined = scores[i] - weight * Double(costs[k] ?? cheapest) / Self.costPerNat
      if combined > bestScore {
        bestScore = combined
        best = i
      }
    }
    return best
  }

  /// Texts for the model to score besides its own candidates `texts` (best first) for `reading` (hiragana): when the
  /// cheapest path through the dictionary has a proper noun with kanji or a user dictionary word the AI's top lacks,
  /// that path's text and the top with those words put in for the part of it that reads as theirs (アザミヒラ → 莇平,
  /// 西換気 → 西神吉; found by the cheapest reading of the top through the dictionary, or by the kana of the word if
  /// the dictionary cannot read the top). They may be among `texts` (the model may
  /// have the dictionary's text further down its list).
  public func propose(reading: String, texts: [String]) -> [String] {
    guard let top = texts.first, let path = bestPath(reading) else { return [] }
    let nouns = path.properNouns.filter {
      ($0.user || $0.surface.contains(where: AIReadingChecker.isKanji)) && !top.contains($0.surface)
    }
    guard !nouns.isEmpty else { return [] }
    var substituted = top
    if let boundaries = compute(Array(top), reading: Array(reading))?.boundaries {
      // text position at each reading position where a token of the top's cheapest reading starts or ends
      var textAt: [Int: Int] = [:]
      for b in boundaries { textAt[b.reading] = b.text }
      var chars = Array(top)
      for n in nouns.sorted(by: { $0.start > $1.start }) {
        guard let from = textAt[n.start], let to = textAt[n.start + n.key.count], from <= to else { continue }
        chars.replaceSubrange(from..<to, with: Array(n.surface))
      }
      substituted = String(chars)
    } else {
      for n in nouns {
        for kana in [Japanese.hiraganaToKatakana(n.key), n.key] where substituted.contains(kana) {
          substituted = substituted.replacing(kana, with: n.surface)
        }
      }
    }
    var out: [String] = []
    for t in [path.text, substituted] where t != top && !out.contains(t) {
      out.append(t)
    }
    return out
  }

  public typealias DictionaryPath = (
    text: String, properNouns: [(surface: String, key: String, start: Int, user: Bool)]
  )

  private struct PathCache {
    var revision = 0
    var entry: (reading: String, generation: Int, path: DictionaryPath)?
  }
  private let lastPath = Mutex(PathCache())

  /// Drafting, proper noun hints and the final proposals share one query.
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
      pieces.map(\.value).joined(),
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

  /// Outgoing dictionary edges at each reading position. Kana and literal input
  /// remain available even when no word covers a position.
  public func lattice(_ reading: String) -> [[(end: Int, text: String)]] {
    let chars = Array(reading)
    return chars.indices.map { i in
      var edges: [(end: Int, text: String)] = []
      let literal = String(chars[i])
      edges.append((i + 1, literal))
      let kana = Japanese.hiraganaToKatakana(literal)
      if kana != literal { edges.append((i + 1, kana)) }
      for word in lookupPrefix(String(chars[i...])) where word.keyLength > 0 && i + word.keyLength <= chars.count {
        let text = String(word.value)
        if !text.isEmpty && !text.contains("\n") { edges.append((i + word.keyLength, text)) }
      }
      // Add attested compound readings after a possible first member.
      // Do not revive entries removed by a dictionary update.
      if i > 0 && chars[i - 1].isLetter && Rendaku.initials.contains(chars[i]) {
        for end in (i + 1)...min(chars.count, i + Rendaku.longest) {
          let key = String(chars[i..<end])
          guard let forms = Rendaku.words[key] else { continue }
          let plain =
            String(String(chars[i]).decomposedStringWithCanonicalMapping.unicodeScalars.prefix(1)) + key.dropFirst()
          let entries = lookupPrefix(plain)
          for form in forms where !edges.contains(where: { $0.end == end && $0.text == form }) {
            if entries.contains(where: { $0.keyLength == end - i && String($0.value) == form }) {
              edges.append((end, form))
            }
          }
        }
      }
      return edges
    }
  }

  /// The text without its kanji ("西換気に行って" → "に って" without the space).
  static func kanaSkeleton(_ text: String) -> String {
    String(text.filter { !AIReadingChecker.isKanji($0) })
  }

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
    init(user: Bool) { self.user = user }
    func onKey(_ key: String) -> DictionaryCallbackResult { .traverseContinue }
    func onActualKey(_ key: String, _ actualKey: String, _ numExpanded: Int) -> DictionaryCallbackResult {
      .traverseContinue
    }
    func onToken(_ key: String, _ expandedKey: String, _ token: Token) -> DictionaryCallbackResult {
      words.append(
        Word(
          keyLength: token.key.count, value: Array(token.value), lid: token.lid, rid: token.rid, cost: token.cost,
          user: user))
      return .traverseContinue
    }
    func isKanaModifierInsensitiveConversion() -> Bool { false }
  }

  /// The cheapest reading of the text `t` as the reading `r`: its cost and the (text, reading) positions where its
  /// tokens start and end; nil if the dictionary cannot produce the text.
  private func compute(_ t: [Character], reading r: [Character]) -> (
    cost: Int, boundaries: [(text: Int, reading: Int)]
  )? {
    let n = t.count
    let m = r.count
    guard n > 0, m > 0 else { return nil }
    struct State {
      var cost: Int
      /// the previous (index into `best`, right id)
      var back: (k: Int, rid: UInt16)?
    }
    // best[i * (m + 1) + j]: right id of the last token → state, for text[..<i] read as reading[..<j]
    var best = [[UInt16: State]](repeating: [:], count: (n + 1) * (m + 1))
    best[0] = [0: State(cost: 0, back: nil)]
    var words: [Int: [Word]] = [:]
    func wordsAt(_ j: Int) -> [Word] {
      if let w = words[j] { return w }
      let found = lookupPrefix(String(r[j...]))
      words[j] = found
      return found
    }
    func relax(_ i: Int, _ j: Int, _ rid: UInt16, _ cost: Int, _ back: (k: Int, rid: UInt16)) {
      let k = i * (m + 1) + j
      if let old = best[k][rid], old.cost <= cost { return }
      best[k][rid] = State(cost: cost, back: back)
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
              i + w.value.count, j + w.keyLength, w.rid, c.cost + connector.getTransitionCost(rid, w.lid) + w.cost,
              (k, rid))
          }
        }
        // a character read as itself (katakana as hiragana); digits / Latin runs as 1...8 reading characters
        let ch = t[i]
        if Self.hiragana(ch) == r[j] {
          for (rid, c) in states { relax(i + 1, j + 1, rid, c.cost + Self.unknownCost, (k, rid)) }
        } else if ch.isNumber || (ch.isLetter && ch.isASCII) {
          for l in 1...8 where j + l <= m {
            for (rid, c) in states { relax(i + 1, j + l, rid, c.cost + Self.unknownCost, (k, rid)) }
          }
        }
      }
    }
    let endK = n * (m + 1) + m
    guard
      let end = best[endK].min(by: {
        $0.value.cost + connector.getTransitionCost($0.key, 0) < $1.value.cost + connector.getTransitionCost($1.key, 0)
      })
    else { return nil }
    var boundaries: [(text: Int, reading: Int)] = [(n, m)]
    var at: (k: Int, rid: UInt16)? = (endK, end.key)
    while let (k, rid) = at, let state = best[k][rid], let back = state.back {
      boundaries.append((back.k / (m + 1), back.k % (m + 1)))
      at = back
    }
    return (end.value.cost + connector.getTransitionCost(end.key, 0), boundaries.reversed())
  }

  /// Katakana → hiragana (other characters unchanged).
  static func hiragana(_ c: Character) -> Character {
    guard c.unicodeScalars.count == 1, let u = c.unicodeScalars.first, (0x30A1...0x30F6).contains(u.value),
      let h = Unicode.Scalar(u.value - 0x60)
    else { return c }
    return Character(h)
  }
}
