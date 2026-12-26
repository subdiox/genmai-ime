import Foundation

// Swift100 dictionary drafts, verified by the causal decoder. A changed
// sequence must pass another forward evaluation before it can be accepted.
struct DraftSearch {
  typealias Tokens = [Int32]
  typealias Nodes = Set<Int>
  struct Proposal {
    let start: Int
    var tokens: Tokens
    let state: Nodes
  }
  let graph: Lattice
  let prompt: Tokens
  let decoder: TreeDecoder
  let width: Int

  private struct Logits {
    let offsets: [Int]
    let buffer: UnsafeBufferPointer<Float>
    subscript(_ i: Int, _ token: Int32) -> Float { buffer[offsets[i] + Int(token)] }
    func sum(_ tokens: Tokens, _ length: Int) -> Float {
      (0..<length).reduce(0) { $0 + self[$1, tokens[$1]] }
    }
  }

  private func verify(_ proposal: Proposal, _ scores: Logits, top: Tokens = [], states: [Nodes] = []) -> (Tokens, Bool)
  {
    let x = proposal.tokens
    var seq = Array(x.prefix(proposal.start))
    var state = proposal.state
    for i in proposal.start..<scores.offsets.count {
      let choices = graph.transitions(state)
      guard
        let token = choices.keys.max(by: {
          let a = scores[i, $0]
          let b = scores[i, $1]
          return a == b ? $0 > $1 : a < b
        })
      else { break }
      if token == 3 { return (seq, true) }
      seq.append(token)
      state = choices[token] ?? []
      if !states.isEmpty && (i >= x.count || x[i] != token) {
        let end = min(states.count, i + 9)
        for k in min(end, max(1, i - 6))..<end where !state.isDisjoint(with: states[k]) {
          return (seq + top[k...], false)
        }
      }
    }
    return (seq, false)
  }

  private func scan(_ x: Tokens, _ scores: Logits, _ have: inout [Tokens: Float], _ states: inout [Nodes]) -> [Proposal]
  {
    var state: Nodes = [0]
    var forks = [(Float, Int, Int32)]()
    let local = x.indices.map { scores[$0, x[$0]] }
    var sum: Float = 0
    for j in x.indices {
      states.append(state)
      var choices = graph.transitions(state)
      if choices.removeValue(forKey: 3) != nil { have[Array(x.prefix(j))] = sum + scores[j, 3] }
      if choices.count > 1 {
        let loss = local.dropFirst(j + 1).prefix(4).reduce(0, +)
        let best = choices.keys.sorted {
          let a = scores[j, $0]
          let b = scores[j, $1]
          return a == b ? $0 < $1 : a > b
        }.prefix(8)
        for token in best where token != x[j] {
          let adjusted = local[j] - scores[j, token] + max(-8, 0.85 * loss)
          if adjusted < 5 { forks.append((adjusted, j, token)) }
        }
      }
      sum += local[j]
      state = choices[x[j]] ?? []
    }
    states.append(state)
    have[x] = sum + scores[x.count, 3]
    return forks.sorted(by: <).prefix(width - 1).map { _, j, t in
      let s = graph.transitions(states[j])[t] ?? []
      let next = (max(1, j - 4)..<min(states.count, j + 9)).first { !s.isDisjoint(with: states[$0]) } ?? j + 1
      let tokens = Array(x.prefix(j)) + [t] + Array(x[next...])
      return Proposal(start: j + 1, tokens: tokens, state: s)
    }
  }

  func generate(_ initial: Tokens) throws -> [(Tokens, Float)]? {
    var top = initial
    var have = [Tokens: Float]()
    var states = [Nodes]()
    var pending = [Proposal]()
    for _ in 0..<20 {
      guard prompt.count + top.count + 6 <= 1024 else { return nil }
      try decoder.evaluateDrafts(prompt, [top], lookahead: 6) { _, rows, buffer in
        let scores = Logits(offsets: rows, buffer: buffer)
        let (seq, done) = verify(Proposal(start: 0, tokens: top, state: [0]), scores)
        // A matching prefix ending at EOS already has every required logit.
        if done && top.starts(with: seq) { pending = scan(seq, scores, &have, &states) }
        top = seq
      }
      if !have.isEmpty { break }
    }
    guard !have.isEmpty else { return nil }
    for _ in 0..<7 {
      if pending.isEmpty { break }
      let proposals = pending.filter { prompt.count + $0.tokens.count + 5 <= 640 }.sorted {
        $0.tokens.count < $1.tokens.count
      }
      pending = []
      try decoder.evaluateDrafts(prompt, proposals.map(\.tokens), lookahead: 4) { i, rows, buffer in
        let proposal = proposals[i]
        let x = proposal.tokens
        let scores = Logits(offsets: rows, buffer: buffer)
        let (seq, done) = verify(proposal, scores, top: top, states: states)
        if done && seq == x {
          have[x] = scores.sum(x, x.count) + scores[x.count, 3]
        } else {
          let match = zip(x, seq).prefix { $0 == $1 }.count
          if scores.sum(x, match) >= (have.values.max() ?? -.infinity) - 5 {
            pending.append(Proposal(start: proposal.start, tokens: seq, state: proposal.state))
          }
        }
      }
    }
    return have.sorted { $0.value == $1.value ? $0.key.lexicographicallyPrecedes($1.key) : $0.value > $1.value }.prefix(
      width
    ).map { ($0.key, $0.value) }
  }
}

extension Hybrid {
  static func variants(_ hypotheses: Scores) -> [String] {
    guard let first = hypotheses.first else { return [] }
    let base = Array(first.text)
    var edits = [(Int, Int, [Character], Double)]()
    for (text, score) in hypotheses.dropFirst() where first.score - score <= 4 {
      let word = Array(text)
      let start = zip(base, word).prefix { $0 == $1 }.count
      let end = zip(base.dropFirst(start).reversed(), word.dropFirst(start).reversed()).prefix { $0 == $1 }.count
      edits.append((start, base.count - end, Array(word[start..<word.count - end]), first.score - score))
    }
    var seen = Set(hypotheses.map(\.text))
    var out = [String]()
    for (i, j, a, da) in edits {
      for (k, l, b, db) in edits where j <= k && i < k && da + db <= 4 {
        let left = String(base[..<i]) + String(a) + String(base[j..<k])
        let value = left + String(b) + String(base[l...])
        if seen.insert(value).inserted { out.append(value) }
        if seen.count >= 10 { return out }
      }
    }
    return out
  }
}
