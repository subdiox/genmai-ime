import Foundation
import GenmaiBase
import GenmaiClient
import GenmaiCore

typealias Pool = [(text: String, cost: Int)]
typealias Scores = [(text: String, score: Double)]
package final class Hybrid {
  struct Config: Decodable {
    let shortlist, combine: [Float]
    let sentence, reliability: [Double]
    let version, format: String
  }
  let config: Config
  // Only reuse complete, unchanged chunks in the most recent composition.
  // Dictionary updates (including learned words) reassign dictionary.
  private var prefix: (context: String, width: Int, chunks: [String], scores: [Scores])?
  // The context-free reader pass is identical for a repeated reading
  // with the same dictionary proposals. Never cache surrounding text.
  private var priors = [[Int32]: [Float]]()
  private var generation: Int?
  var dictionary: AIDictionaryScorer? {
    didSet {
      priors.removeAll()
      generation = nil
      prefix = nil
    }
  }
  package let decoder: TreeDecoder
  let tokenizer: GenmaiTokenizer
  let ranker: CandidateRanker
  let lexical: LexicalTable
  var cache = [Character: [Int32]]()
  package convenience init(_ root: URL, data: String) throws {
    try self.init(root, dictionary: AIDictionaryScorer(dataManager: OssDataManager.create(path: data)))
  }
  init(_ root: URL, dictionary: AIDictionaryScorer?) throws {
    config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: root.appending(path: "genmai_coreml.json")))
    guard config.format == GenmaiModelRelease.coreMLFormat,
      config.version == GenmaiModelRelease.modelVersionString,
      config.shortlist.count == 16, config.combine.count == 24, config.sentence.count == 6,
      config.reliability.count == 50
    else { throw ModelFileError("Invalid rank weights") }
    lexical = try LexicalTable(directory: root)
    ranker = try CandidateRanker(
      vocabulary: CharacterVocabulary(directory: root), lexical: lexical, shortlist: config.shortlist,
      combine: config.combine)
    tokenizer = try GenmaiTokenizer(url: root.appending(path: "tokenizer.json"))
    self.dictionary = dictionary
    decoder = try TreeDecoder(root.path, gpu: ProcessInfo.processInfo.environment["GENMAI_GPU"] == "1")
  }
  func evaluate(_ rows: [PackedInput]) throws -> [Float] {
    // Choose the lowest-cost partition of length-sorted rows. Padding short
    // candidates to one long outlier doubles the work on the Neural Engine.
    let order = rows.indices.sorted { rows[$0].ids.count > rows[$1].ids.count }
    var plan = Array(repeating: (cost: Int.max, batch: 0, length: 0), count: rows.count + 1)
    plan[rows.count].cost = 0
    for i in order.indices.reversed() {
      let length = rows[order[i]].ids.count
      for (batch, n, cost) in [
        (12, 16, 35), (12, 32, 70), (12, 64, 135), (32, 12, 71), (32, 16, 81), (32, 32, 164), (32, 64, 330),
      ] where n >= length {
        let total = cost + plan[min(rows.count, i + batch)].cost
        if total < plan[i].cost { plan[i] = (total, batch, n) }
      }
      guard plan[i].batch > 0 else { throw GenmaiError.invalidInput }
    }
    var result = [Float](repeating: 0, count: rows.count)
    var start = 0
    while start < order.count {
      let (_, size, n) = plan[start]
      let batch = order[start...].prefix(size)
      var x = [Int32](repeating: 0, count: 2 * size * n)
      var out = [Float](repeating: 0, count: size)
      for i in 0..<size { x[i * n] = 2 }
      for (i, index) in batch.enumerated() {
        let row = rows[index]
        for (j, id) in row.ids.enumerated() { x[i * n + j] = id }
        for j in row.boundary..<n { x[(i + size) * n + j] = 1 }
      }
      let reusable = size == 32 && batch.allSatisfy { rows[$0].boundary == 1 }
      if reusable, let scores = priors[x] {
        out = scores
      } else {
        try decoder.rank(x, size, n, &out)
        if reusable {
          if priors.count >= 96 { priors.removeAll(keepingCapacity: true) }
          priors[x] = out
        }
      }
      for (i, index) in batch.enumerated() { result[index] = out[i] }
      start += batch.count
    }
    return result
  }
  func encode(_ text: String) -> [Int32] {
    tokenizer.encode(text.replacingOccurrences(of: " ", with: "　").replacingOccurrences(of: "\n", with: ""))
  }
  func prompt(_ reading: String, _ context: String, _ hint: String = "") -> [Int32] {
    let prefix = context.isEmpty ? "" : "\u{ee02}" + context.suffix(500)
    return [2] + encode(prefix + "\u{ee00}" + Japanese.hiraganaToKatakana(reading) + hint + "\u{ee01}")
  }
  func generate(
    _ reading: String, _ context: String, _ width: Int, _ paths: Paths,
    verified: inout [[Int32]: (boundary: Int, score: Float)]
  ) throws -> Scores {
    var parts = [String]()
    var pending = ""
    for ch in reading {
      pending.append(ch)
      if "、。，．！？!?".contains(ch) {
        parts.append(pending)
        pending = ""
      }
    }
    if !pending.isEmpty { parts.append(pending) }
    var chunks = [String]()
    for part in parts {
      if let last = chunks.last, last.count + part.count <= 40 {
        chunks[chunks.count - 1] += part
      } else {
        chunks.append(part)
      }
    }
    var hypotheses: Scores = [("", 0)]
    let revision = paths.dictionary.generation
    if generation != revision {
      generation = revision
      prefix = nil
    }
    if prefix?.context != context || prefix?.width != width {
      prefix = nil
    }
    let reusable = zip(prefix?.chunks ?? [], chunks).prefix { $0 == $1 }.count
    var scores = Array((prefix?.scores ?? []).prefix(reusable))
    if let last = scores.last { hypotheses = last }
    for (index, chunk) in chunks.enumerated().dropFirst(reusable) {
      try Task.checkCancellation()
      let graph = chunks.count == 1 ? paths : Paths(chunk, paths.dictionary)
      let lattice = graph.lattice { c in
        if let ids = self.cache[c] { return ids }
        let ids = self.encode(String(c))
        self.cache[c] = ids
        return ids
      }
      let hint = graph.hint()
      var next = Scores()
      // Generate under the leading history, then combine all chunk scores.
      let limit = 2 * chunk.count + 8
      let history = hypotheses[0].text
      var ids = prompt(chunk, context + history, hint)
      if ids.count + limit > 1024 { ids = [2] + ids.suffix(1023 - limit) }
      if width == 6 {
        // The short-input route always fits in a single chunk.
        let beams = try decoder.search(ids, lattice, width, limit)
        for beam in beams where beam.finished { verified[ids + beam.tokens + [3]] = (ids.count, beam.score) }
        next = beams.map { (String(tokenizer.decode($0.tokens).prefix(while: { $0 != "\n" })), Double($0.score)) }
      } else {
        let initial = graph.best()?.words.map(\.text).joined() ?? chunk
        let search = DraftSearch(graph: lattice, prompt: ids, decoder: decoder, width: width)
        let candidates: [([Int32], Float)]
        if let results = try search.generate(encode(initial)) {
          candidates = results
          if chunks.count == 1 {
            for (tokens, score) in results { verified[ids + tokens + [3]] = (ids.count, score) }
          }
        } else {
          candidates = try decoder.search(ids, lattice, 4, limit).map { ($0.tokens, $0.score) }
        }
        for (tokens, score) in candidates {
          let suffix = String(tokenizer.decode(tokens).prefix(while: { $0 != "\n" }))
          for hypothesis in hypotheses { next.append((hypothesis.text + suffix, hypothesis.score + Double(score))) }
        }
      }
      guard !next.isEmpty else { return [] }
      var seen = Set<String>()
      hypotheses = Array(next.sorted { $0.score > $1.score }.filter { seen.insert($0.text).inserted }.prefix(width))
      if index + 1 < chunks.count {
        scores.append(hypotheses)
        prefix = (context, width, Array(chunks.prefix(index + 1)), scores)
      }
    }
    return hypotheses
  }
  func sentence(_ reading: String, _ context: String, _ width: Int, _ paths: Paths) throws -> Scores {
    // Only reuse a complete log probability for an identical token sequence
    // and prompt boundary within this request.
    var verified = [[Int32]: (boundary: Int, score: Float)]()
    var h = try generate(reading, context, width, paths, verified: &verified)
    guard !h.isEmpty else { return [(reading, 0)] }
    if width != 6 && h.count == 1 { return h }
    let originalCount = h.count
    if width != 6 && (3..<10).contains(h.count) && context.count <= 80 && reading.count <= 40 && paths.hint().isEmpty {
      for variant in Self.variants(h) where paths.best(variant) != nil { h.append((variant, 0)) }
    }
    let plain = prompt(reading, "")

    let withContext = prompt(reading, String(context.suffix(80)))
    var seq = [[Int32]]()
    var starts = [Int]()
    var costs = [Int?]()
    var prefixes = [String: [Int32]]()
    var reused = [Int: Float]()
    for (text, _) in h {
      try Task.checkCancellation()
      let y = encode(text)
      for n in [max(0, 40 - text.count), 100] {
        let left = String(context.suffix(n))
        let p = prefixes[left] ?? ([2] + encode("\u{ee02}" + left))
        prefixes[left] = p
        seq.append(p + y)
        starts.append(p.count)
      }
      for p in [withContext, plain] {
        let input = p + y + [3]
        if let value = verified[input], p.count == value.boundary { reused[seq.count] = value.score }
        seq.append(input)
        starts.append(p.count)
      }
      costs.append(paths.best(text)?.cost)
    }
    // Group common prompts so they share nodes within each scoring tree.
    let order = seq.indices.filter { reused[$0] == nil }.sorted { seq[$0].lexicographicallyPrecedes(seq[$1]) }
    var logits = Array(repeating: Float.zero, count: seq.count)
    for (index, value) in reused { logits[index] = value }
    let values = try decoder.score(order.map { seq[$0] }, order.map { starts[$0] })
    for (i, idx) in order.enumerated() { logits[idx] = values[i] }
    let least = costs.compactMap { $0 }.min() ?? 0
    var result = Scores()
    for i in h.indices {
      let penalty = min(15, Double((costs[i] ?? least) - least) / 1000)
      let features =
        [i < originalCount ? h[i].score : Double(logits[4 * i + 2])] + logits[i * 4..<i * 4 + 4].map { Double($0) } + [
          -penalty
        ]
      let score = zip(features, config.sentence).reduce(0.0) { $0 + $1.0 * $1.1 }
      result.append((h[i].text, score))
    }
    return result.sorted { $0.score > $1.score }
  }
  package func convert(_ raw: String, _ left: String) throws -> String {
    try candidates(raw, left).first?.text ?? raw
  }

  func candidates(_ raw: String, _ left: String) throws -> Scores {
    try Task.checkCancellation()
    guard let dictionary else { throw GenmaiError.badModel("dictionary unavailable") }
    if raw.isEmpty { return [] }
    if cache.count > 8192 { cache.removeAll(keepingCapacity: true) }
    guard raw.count <= 160 else { throw GenmaiError.invalidInput }
    let r = Japanese.katakanaToHiragana(raw)
    let c = String(left.suffix(140))
    guard !r.isEmpty else { return [] }

    var pool = Pool()
    var short = Scores()
    if (1...8).contains(c.count) && r.count <= 19 && !(c + r).contains(/[。、？！,.?!「」，]/) {
      pool = dictionary.candidates(r)
      short = try ranker.rank(pool, reading: r, context: c, evaluate: evaluate).prefix(6).map { ($0.text, $0.score) }
      if short.count >= 2 && short[0].score - short[1].score >= 4 { return short }
    }
    let paths = Paths(r, dictionary)
    let long = try sentence(r, c, short.isEmpty ? 10 : 6, paths)
    guard let a = short.first?.text, let b = long.first?.text, a != b else { return long }
    // Scores from different heads are not comparable. Keep the winning head's order.
    let preferReader = confidence(c, r, pool, paths, short, long) >= 0
    let primary = preferReader ? short : long
    let alternate = preferReader ? long : short
    var seen = Set(primary.map(\.text))
    var combined = primary
    for item in alternate where seen.insert(item.text).inserted {
      combined.append((item.text, (combined.last?.score ?? 0) - 1))
    }
    return combined
  }
  func confidence(_ c: String, _ r: String, _ pool: Pool, _ paths: Paths, _ s: Scores, _ g: Scores) -> Double {
    let a = s[0].text
    let b = g[0].text
    let words = Set(paths.rows[0].filter { $0.end == r.count && $0.cost != 7000 }.map(\.text))
    func flag(_ x: Bool) -> Double { x ? 1 : 0 }
    func spread(_ x: Scores) -> [Double] { [1, 2, 4].map { min(1, (x[0].score - x[min(x.count - 1, $0)].score) / 6) } }
    func chars(_ w: String) -> [Double] {
      let parts = paths.best(w)?.words.count ?? 0
      let kan = w.filter { ("一"..."龥").contains($0) || $0 == "々" }
      let delta = pool.first(where: { $0.text == w }).map { Double($0.cost - pool[0].cost) / 2300 } ?? 2
      return [
        flag(words.contains(w)), flag(lexical.contains(w)), Double(w.count) / 6, Double(parts) / 4,
        Double(kan.count) / 3, flag(kan.isEmpty), flag(w.contains(/[ァ-ヺ]/)), flag(w == r), flag(w.last == r.last),
        flag(w.contains(/[ぁ-ん]/)), Double(Set(kan).intersection(c).count), flag(w.contains(/[一-龥][ぁ-ん]+[一-龥]/)),
        min(2, delta), flag(w == pool[0].text),
      ]
    }
    func prefix(_ w: String) -> Double {
      for n in stride(from: w.count, through: 1, by: -1) where lexical.contains(String(w.prefix(n))) {
        return Double(n) / 3
      }
      return 0
    }
    let near = pool.filter { $0.cost - pool[0].cost < 3800 && $0.text.contains(/[一-龥]/) }
    let useful = near.filter { words.contains($0.text) && lexical.contains($0.text) }.count
    let sb = s.first { $0.text == b }
    let ga = g.first { $0.text == a }
    var features: [Double] = [
      1, Double(c.count) / 6, Double(r.count) / 8, Double(near.count) / 16, Double(min(useful, 2)) / 2,
      Double(min(words.count, 4)) / 4, flag(c.contains(/[がにをのへでともは]$/)), Double(c.matches(of: /[一-龥]/).count) / 3,
    ]
    features += [
      min(1.5, max(-1.5, s[0].score / 8)), max(-2, g[0].score / Double(r.count) / 4), flag(ga != nil), flag(sb != nil),
    ]
    features += [
      min(1, (s[0].score - (sb?.score ?? s[0].score - 8)) / 8),
      min(1, (g[0].score - (ga?.score ?? g[0].score - 8)) / 8),
    ]
    features += spread(s) + spread(g) + chars(a) + chars(b) + [prefix(a), prefix(b)]
    return zip(features, config.reliability).reduce(0.0) { $0 + $1.0 * $1.1 }
  }
}
