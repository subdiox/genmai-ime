import Foundation

struct CandidateRanker {
  let vocabulary: CharacterVocabulary
  let lexical: LexicalTable
  let shortlist: [Float]
  let combine: [Float]
  func rank(
    _ pool: [(text: String, cost: Int)], reading: String, context: String, evaluate: ([PackedInput]) throws -> [Float]
  ) throws -> [GenmaiCandidate] {
    guard let best = pool.first else { return [] }
    let texts = pool.map(\.text)
    let inputsWithContext = texts.map { vocabulary.pack(context, reading, $0) }
    let all = try evaluate(inputsWithContext + (context.isEmpty ? [] : texts.map { vocabulary.pack("", reading, $0) }))
    let scores = Array(all.prefix(texts.count))
    let prior = Array(all.suffix(texts.count))
    var features = pool.indices.map { i in
      lexical.features(
        context: context, text: texts[i], readingLength: reading.unicodeScalars.count,
        costDelta: pool[i].cost - best.cost, score: scores[i], prior: prior[i])
    }
    func dot(_ row: [Float], _ weights: [Float]) -> Float {
      zip(row, weights).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
    let initial = features.map { dot($0, shortlist) }
    let order = pool.indices.sorted { initial[$0] > initial[$1] }
    let finalists = order.prefix(6)
    let active = (0..<8).filter { combine[16 + $0] != 0 }
    var inputs: [PackedInput] = []
    for i in finalists {
      let text = texts[i]
      for view in active {
        let row: PackedInput =
          switch view {
          case 0: vocabulary.pack("。" + context, reading, text)
          case 1: vocabulary.pack("その" + context, reading, text)
          case 2: vocabulary.pack(String(context.unicodeScalars.suffix(5)), reading, text)
          case 3: vocabulary.pack(context, "", text)
          case 4: vocabulary.pack("", "", text)
          case 5: vocabulary.pack(context, reading, text + "。")
          case 6: vocabulary.pack(context.replacing(/[ぁ-ん]+$/, with: ""), reading, text)
          default: vocabulary.pack("「" + context, reading, text)
          }
        inputs.append(row)
      }
    }
    let views = try evaluate(inputs)
    var final = initial
    for (offset, i) in finalists.enumerated() {
      var extra = [Float](repeating: 0, count: 8)
      for (j, view) in active.enumerated() {
        let score = views[offset * active.count + j]
        extra[view] = view == 4 ? prior[i] - score : score - max(-20, scores[i])
      }
      features[i] += extra
      final[i] = dot(features[i], combine)
    }
    try Task.checkCancellation()
    let sorted = finalists.sorted { final[$0] > final[$1] } + order.dropFirst(6)
    return sorted.map { GenmaiCandidate(text: texts[$0], score: Double(final[$0])) }
  }
}
