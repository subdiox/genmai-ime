import CoreML
import Foundation
import GenmaiClient

private let rows = 10
private let vocabulary = 6000
private let blocked = Float16(-10000)
private enum DecoderError: Error { case invalidInput, invalidOutput }

private func tensor<T>(_ data: [T], _ shape: Int...) throws -> MLMultiArray {
  let array = try MLMultiArray(
    shape: shape.map(NSNumber.init(value:)), dataType: T.self == Int32.self ? .int32 : .float16)
  guard array.count == data.count else { throw DecoderError.invalidInput }
  try data.withUnsafeBytes { raw in
    guard let base = raw.baseAddress else { throw DecoderError.invalidInput }
    array.dataPointer.copyMemory(from: base, byteCount: raw.count)
  }
  return array
}

// Packed trie from the live dictionary. A terminal token can also begin a longer word.
struct Lattice {
  let children: [[Int32: Int]]
  let endings: [[Int]]
  let final: Int

  func transitions(_ nodes: Set<Int>) -> [Int32: Set<Int>] {
    var result: [Int32: Set<Int>] = [:]
    for node in nodes {
      for (token, next) in children[node] {
        result[token, default: []].insert(next)
        result[token, default: []].formUnion(endings[next])
      }
    }
    if nodes.contains(final) { result[3] = [] }
    return result
  }
}

private struct Tree {
  var ids = [Int32]()
  var parents = [Int]()
  var index = [Int: Int]()
  mutating func insert(_ tokens: [Int32], limit: Int) -> [Int]? {
    var path = [Int]()
    var parent = -1
    for (i, token) in tokens.enumerated() {
      let key = (parent + 1) * vocabulary + Int(token)
      if let slot = index[key] {
        parent = slot
      } else {
        if ids.count + tokens.count - i > limit { return nil }
        index[key] = ids.count
        parents.append(parent)
        parent = ids.count
        ids.append(token)
      }
      path.append(parent)
    }
    return path
  }
}

package final class TreeDecoder {
  private let decoder: CompiledProgram
  private let reader: CompiledProgram
  private var temporary: [URL] = []
  private var models: [String: MLModel] = [:]
  private let units: MLComputeUnits
  package init(_ path: String, gpu: Bool) throws {
    let root = URL(fileURLWithPath: path)
    var paths = [URL]()
    func compile(_ name: String) throws -> URL {
      let compiled = root.appendingPathComponent(name + ".mlmodelc")
      if FileManager.default.fileExists(atPath: compiled.path) { return compiled }
      let out = try MLModel.compileModel(at: root.appendingPathComponent(name + ".mlpackage"))
      paths.append(out)
      return out
    }
    decoder = try CompiledProgram(compile("decoder"))
    reader = try CompiledProgram(compile("reader"))
    temporary = paths
    units = gpu ? .cpuAndGPU : .cpuAndNeuralEngine
  }
  deinit { for file in temporary { try? FileManager.default.removeItem(at: file) } }

  package func prepare() throws {
    // Check every function before reporting ready, but don't retain large long-input
    // scorers until the user actually needs them.
    for names in GenmaiModelRelease.functions.values {
      for name in names {
        try Task.checkCancellation()
        try autoreleasepool {
          _ = try function(name)
          if name == "tree512" || name == "tree1024" { models[name] = nil }
        }
      }
    }
  }

  private func function(_ name: String) throws -> MLModel {
    if let m = models[name] { return m }
    let program = GenmaiModelRelease.functions["reader"]?.contains(name) == true ? reader : decoder
    let m = try program.load(name, units: units)
    models[name] = m
    return m
  }

  func rank(_ tokens: UnsafePointer<Int32>, _ batch: Int, _ n: Int, _ result: UnsafeMutablePointer<Float>) throws {
    guard (batch == 32 && [12, 16, 32, 64].contains(n)) || (batch == 12 && [16, 32, 64].contains(n)) else {
      throw DecoderError.invalidInput
    }
    try Task.checkCancellation()
    let model = try function(batch == 12 ? (n == 16 ? "views" : "views" + String(n)) : n == 32 ? "main" : "score\(n)")
    let a = try MLMultiArray(shape: [2, NSNumber(value: batch), NSNumber(value: n)], dataType: .int32)
    a.dataPointer.copyMemory(from: tokens, byteCount: a.count * 4)
    let input = try MLDictionaryFeatureProvider(dictionary: ["tokens": a])
    guard let out = try model.prediction(from: input).featureValue(for: "scores")?.multiArrayValue, out.count == batch
    else { throw DecoderError.invalidOutput }
    for i in 0..<batch { result[i] = out[i].floatValue }
  }

  private func predict(_ name: String, _ data: [String: MLMultiArray]) throws -> MLMultiArray {
    try Task.checkCancellation()
    let m = try function(name)
    let input = try MLDictionaryFeatureProvider(dictionary: data)
    let out = try m.prediction(from: input)
    guard let logits = out.featureValue(for: "logp")?.multiArrayValue, logits.dataType == .float32,
      logits.shape.last?.intValue == vocabulary, logits.strides.last?.intValue == 1
    else { throw DecoderError.invalidOutput }
    return logits
  }

  private func read(_ a: MLMultiArray, _ row: Int) -> [Float] {
    let stride = a.strides[0].intValue
    return a.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)[row * stride..<row * stride + vocabulary]) }
  }

  private func tree(_ t: Tree) throws -> MLMultiArray {
    guard let n = GenmaiModelRelease.treeLengths.first(where: { $0 >= t.ids.count }) else {
      throw DecoderError.invalidInput
    }
    var positions = [Int32](repeating: 0, count: n)
    var mask = [Float16](repeating: blocked, count: n * n)
    for i in 0..<n {
      mask[i * n + i] = 0
      if i >= t.ids.count { continue }
      var j = t.parents[i]
      while j >= 0 {
        positions[i] += 1
        mask[i * n + j] = 0
        j = t.parents[j]
      }
    }
    return try predict(
      "tree\(n)",
      [
        "ids": tensor(t.ids + Array(repeating: 0, count: n - t.ids.count), 1, n), "pos": tensor(positions, 1, n),
        "mask": tensor(mask, n, n),
      ])
  }

  // Score only the requested suffixes. Shared prefixes are evaluated once per tree.
  func score(_ sequences: [[Int32]], _ starts: [Int]) throws -> [Float] {
    guard starts.count == sequences.count else { throw DecoderError.invalidInput }
    var result = [Float]()
    while result.count < sequences.count {
      try autoreleasepool {
        let base = result.count
        var t = Tree()
        var paths = [[Int]]()
        for seq in sequences[base...] {
          guard seq.count <= 1025, seq.allSatisfy({ (0..<6000).contains($0) }) else { throw DecoderError.invalidInput }
          let width = max(256, seq.count - 1)
          guard let path = t.insert(Array(seq.dropLast()), limit: width) else { break }
          paths.append(path)
        }
        guard !paths.isEmpty else { throw DecoderError.invalidInput }
        let a = try tree(t)
        let stride = a.strides[0].intValue
        try a.withUnsafeBytes { raw in
          let p = raw.bindMemory(to: Float.self)
          for (i, path) in paths.enumerated() {
            let seq = sequences[base + i]
            let start = starts[base + i]
            guard start > 0, start <= seq.count else { throw DecoderError.invalidInput }
            var sum: Float = 0
            for j in start..<seq.count { sum += p[path[j - 1] * stride + Int(seq[j])] }
            guard sum.isFinite else { throw DecoderError.invalidOutput }
            result.append(sum)
          }
        }
      }
    }
    return result
  }

  struct Beam {
    var tokens = [Int32]()
    var score: Float = 0
    var nodes: Set<Int> = [0]
    var finished = false
  }

  private func logits(_ prompt: [Int32], _ live: [Beam]) throws -> [[Float]] {
    var result = [[Float]]()
    while result.count < live.count {
      var t = Tree()
      var leaves = [Int]()
      for b in live[result.count...] {
        guard let leaf = t.insert(prompt + b.tokens, limit: 1024)?.last else { break }
        leaves.append(leaf)
      }
      guard !leaves.isEmpty else { throw DecoderError.invalidInput }
      let a = try tree(t)
      result += leaves.map { read(a, $0) }
    }
    return result
  }

  // Six-wide constrained search for short, ambiguous inputs. The same
  // traversal is the four-wide fallback when a draft fails to converge.
  func search(_ prompt: [Int32], _ lattice: Lattice, _ width: Int, _ limit: Int) throws -> [Beam] {
    guard (1...rows).contains(width), limit > 0, !prompt.isEmpty, prompt.count + limit <= 1024,
      prompt.allSatisfy({ (0..<6000).contains($0) })
    else { throw DecoderError.invalidInput }
    var live = [Beam()]
    var done = [Beam]()
    for _ in 0..<limit {
      if live.isEmpty || done.count >= width { break }
      try Task.checkCancellation()
      let lp = try autoreleasepool { try logits(prompt, live) }
      let transitions = live.map { lattice.transitions($0.nodes) }
      var best = [(score: Float, row: Int, token: Int32)]()
      for (i, edges) in transitions.enumerated() {
        for token in edges.keys {
          let score = live[i].score + lp[i][Int(token)]
          guard score.isFinite else { throw DecoderError.invalidOutput }
          let j =
            best.firstIndex {
              $0.score < score || ($0.score == score && ($0.row > i || ($0.row == i && $0.token > token)))
            } ?? best.count
          if j < width {
            best.insert((score, i, token), at: j)
            if best.count > width { best.removeLast() }
          }
        }
      }
      var next = [Beam]()
      for (score, i, token) in best {
        var b = live[i]
        b.score = score
        if token == 3 {
          b.finished = true
          done.append(b)
          continue
        }
        b.tokens.append(token)
        guard let nodes = transitions[i][token] else { throw DecoderError.invalidInput }
        b.nodes = nodes
        next.append(b)
      }
      live = next
    }
    return Array(
      (done.isEmpty ? live.filter { $0.nodes.contains(lattice.final) } : done).sorted { $0.score > $1.score }.prefix(
        width))
  }
}

extension TreeDecoder {
  // Paths share the prompt and common output prefixes. The tree mask gives
  // each leaf the same causal history as an independent forward pass.
  func evaluateDrafts(
    _ prompt: [Int32], _ drafts: [[Int32]], lookahead: Int,
    consume: (Int, [Int], UnsafeBufferPointer<Float>) throws -> Void
  ) throws {
    var base = 0
    while base < drafts.count {
      try autoreleasepool {
        var t = Tree()
        var paths = [[Int]]()
        for draft in drafts[base...] {
          let seq = prompt + draft + Array(repeating: Int32(1), count: lookahead)
          guard !prompt.isEmpty, seq.count <= 1024 else { throw DecoderError.invalidInput }
          guard let path = t.insert(seq, limit: max(256, seq.count)) else { break }
          paths.append(Array(path.dropFirst(prompt.count - 1)))
        }
        guard !paths.isEmpty else { throw DecoderError.invalidInput }
        let logits = try tree(t)
        let stride = logits.strides[0].intValue
        try logits.withUnsafeBytes { bytes in
          let raw = bytes.bindMemory(to: Float.self)
          for (j, path) in paths.enumerated() {
            try consume(base + j, path.map { $0 * stride }, raw)
          }
        }
        base += paths.count
      }
    }
  }
}
