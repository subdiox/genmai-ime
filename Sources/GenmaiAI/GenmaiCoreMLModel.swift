import CoreML
import Foundation

/// Each function uses the same weights and accepts a fixed sequence length.
final class GenmaiCoreMLModel {
  private let models: [Int: MLModel]
  private let vocabulary: CharacterVocabulary
  private let config: RankConfig
  private let lexical: LexicalTable

  init(directory: URL) throws {
    config = try RankConfig(directory: directory)
    lexical = try LexicalTable(directory: directory, entries: config.entries)
    vocabulary = try CharacterVocabulary(directory: directory)
    var models: [Int: MLModel] = [:]
    for length in [16, 32, 64] {
      try Task.checkCancellation()
      let options = MLModelConfiguration()
      options.functionName = length == 32 ? "main" : "score\(length)"
      models[length] = try MLModel(contentsOf: directory.appending(path: "genmai.mlmodelc"), configuration: options)
    }
    self.models = models
  }

  func scores(_ rows: [PackedInput]) throws -> [Float] {
    var result: [Float] = []
    for start in stride(from: 0, to: rows.count, by: 32) {
      try Task.checkCancellation()
      let batch = rows[start...].prefix(32)
      let maxLength = batch.map { $0.ids.count }.max() ?? 0
      let n = maxLength <= 16 ? 16 : maxLength <= 32 ? 32 : 64
      guard maxLength <= 64, let model = models[n] else { throw GenmaiError.invalidInput }
      let input = try MLMultiArray(shape: [2, 32, NSNumber(value: n)], dataType: .int32)
      input.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
        buffer.update(repeating: 0)
        for i in 0..<32 {
          // Avoid a fully masked attention row, even for unused lanes.
          buffer[i * n] = 2
          guard i < batch.count else { continue }
          let row = batch[start + i]
          for (j, id) in row.ids.enumerated() { buffer[i * n + j] = id }
          for j in row.boundary..<n { buffer[(32 + i) * n + j] = 1 }
        }
      }
      let features = try MLDictionaryFeatureProvider(dictionary: ["tokens": input])
      let prediction = try model.prediction(from: features)
      guard let output = prediction.featureValue(for: "scores")?.multiArrayValue, output.count == 32
      else { throw GenmaiError.badModel("scores") }
      for i in 0..<batch.count {
        let score = output[i].floatValue
        guard score.isFinite else { throw GenmaiError.badModel("non-finite score") }
        result.append(score)
      }
    }
    return result
  }

  func raw(_ texts: [String], reading: String, context: String) throws -> [Float] {
    try scores(texts.map { vocabulary.pack(context, reading, $0) })
  }

  func rank(_ pool: [(text: String, cost: Int)], reading: String, context: String) throws -> [GenmaiCandidate] {
    guard let best = pool.first else { return [] }
    let texts = pool.map(\.text)
    let scores = try raw(texts, reading: reading, context: context)
    let prior = context.isEmpty ? scores : try raw(texts, reading: reading, context: "")
    var features = pool.indices.map { i in
      lexical.features(
        context: context, text: texts[i], readingLength: reading.unicodeScalars.count,
        costDelta: pool[i].cost - best.cost, score: scores[i], prior: prior[i])
    }
    func dot(_ row: [Float], _ weights: [Float]) -> Float {
      zip(row, weights).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
    let initial = features.map { dot($0, config.shortlist) }
    let order = pool.indices.sorted { initial[$0] > initial[$1] }
    let finalists = order.prefix(6)
    let active = (0..<8).filter { config.combine[16 + $0] != 0 }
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
    let views = try self.scores(inputs)
    var final = initial
    for (offset, i) in finalists.enumerated() {
      var extra = [Float](repeating: 0, count: 8)
      for (j, view) in active.enumerated() {
        let score = views[offset * active.count + j]
        extra[view] = view == 4 ? prior[i] - score : score - max(-20, scores[i])
      }
      features[i] += extra
      final[i] = dot(features[i], config.combine)
    }
    try Task.checkCancellation()
    let sorted = finalists.sorted { final[$0] > final[$1] } + order.dropFirst(6)
    return sorted.map { GenmaiCandidate(text: texts[$0], score: Double(final[$0])) }
  }
}
