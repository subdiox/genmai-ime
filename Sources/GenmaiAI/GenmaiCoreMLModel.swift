// genmai model on Core ML (Neural Engine): the beam search (GenmaiSearch.swift) over a stateful Core ML model.
//
// The model directory holds `genmai.mlpackage` (or a compiled `genmai.mlmodelc`), `genmai_coreml.json`,
// `tokenizer.json` and `config.json`. The package has two functions sharing one `MLState`:
// - "prefill": `ids` (1, C) written to prompt slots start ..< start + C (`pos` (1, C) position ids, `mask` (C, P)
//   additive over the prompt slots); returns the log-probs after each of the C tokens;
// - "decode": `tok` (B, 1) at position `pos` (1,), written to output slots t * B + r (selected by `wsel` (S*B, B)
//   one-hot and `keep` (S*B, 1); a blend, because a dynamic slice update of a state runs on the CPU and splits the
//   Neural Engine graph); `pmask` (1, P) and `smask` (B, S*B) additive.
// - Optional "tree": a short sequence of independent paths with shared prefixes.
//   This function shares the weights but has no mutable KV state.
// Beam reordering does not copy the cache: each row attends to its ancestors' output slots through `smask`. The
// state keeps the last prompt, so a prompt that shares a token prefix with it only prefills the new tail.
//
// A large model is split into `chunks` packages `genmai_0.mlpackage` ... (a package with the weights of more than
// ~12 layers of genmai-310M does not load on the Neural Engine), each with the same two functions for its layers
// and its own state; chunk 0 takes the tokens, the others the previous chunk's `hidden` output, and the last one
// returns the log-probs.
//
// The B rows hold one search, so the contexts of a batch are searched one after another; `GenmaiSearchBound` stops
// those that cannot change the result of an `extend`. Drafts are
// verified with the same tree or stateful decoder as their continuation.

import CoreML
import Foundation

/// `genmai_coreml.json`: the static shapes the package was converted with.
public struct GenmaiCoreMLConfig: Sendable, Codable {
  public static let supportedFormat = "genmai-coreml-1"
  public var format: String
  /// P: prompt KV slots (the longest prompt, with its draft).
  public var promptSlots: Int
  /// S: output KV slots per row (the most decode steps).
  public var outputSteps: Int
  /// B: rows decoded per step (the widest beam).
  public var rows: Int
  /// C: prompt tokens per prefill call.
  public var prefillChunk: Int
  /// Packages the layers are split into (nil: 1, `genmai.mlpackage`).
  public var chunks: Int?
  /// Optional stateless function for short prompt trees.
  public var treeWidth: Int?
  public var sentenceWidths: [Int]?

  enum CodingKeys: String, CodingKey {
    case format
    case promptSlots = "prompt_slots"
    case outputSteps = "output_steps"
    case rows
    case prefillChunk = "prefill_chunk"
    case sentenceWidths = "sentence_widths"
    case treeWidth = "tree_width"
    case chunks
  }

  /// The packages' base names: "genmai", or "genmai_0", "genmai_1", ...
  public var packageNames: [String] {
    let n = chunks ?? 1
    return n == 1 ? ["genmai"] : (0..<n).map { "genmai_\($0)" }
  }
}

/// Predict the next verification pass from the last edit to the dictionary
/// draft. The prediction is only an extra branch of the current causal tree.
struct VerificationHint {
  let context: String
  let reading: String
  let original: [Int32]
  let corrected: [Int32]

  func branch(context: String, reading: String, draft: [Int32], room: Int) -> (fork: Int, tail: [Int32])? {
    guard room > 0, self.context == context, reading.hasPrefix(self.reading),
      original.count == corrected.count
    else { return nil }
    let common = zip(original, draft).prefix { $0 == $1 }.count
    guard let fork = (0..<common).first(where: { original[$0] != corrected[$0] }),
      draft.count - fork <= room
    else { return nil }
    return (fork, Array(corrected[fork..<common]) + draft.dropFirst(common))
  }
}

/// Not Sendable; used from one actor at a time (`GenmaiConverter`).
public final class GenmaiCoreMLModel {
  public static let configFileName = "genmai_coreml.json"

  let modelConfig: GenmaiConfig
  var lattice: (@Sendable (String) -> [[(end: Int, text: String)]]?)?
  private lazy var vocabulary = tokenizer.tokenTrie()
  var properNouns: (@Sendable (String) -> [String])?

  func dictionaryHint(_ reading: String) -> String {
    guard modelConfig.promptFormat == "zenzlc-dict1", let properNouns else { return "" }
    let hint = GenmaiPrompt.hint(properNouns(reading))
    guard !hint.isEmpty,
      GenmaiPrompt.ids(tokenizer, reading: reading, context: "", hint: hint).count <= config.promptSlots
    else { return "" }
    return hint
  }

  public let config: GenmaiCoreMLConfig
  public let tokenizer: GenmaiTokenizer
  /// Seconds spent loading (compiling the package if needed, loading both functions).
  public let loadSeconds: Double
  public private(set) var promptTokensPrefilled = 0
  public private(set) var promptTokensReused = 0
  public private(set) var draftTokensAccepted = 0
  /// Decode calls (one per step of each search).
  public private(set) var decodeSteps = 0
  /// Seconds spent in prefill / decode calls of the model (diagnostics).
  public private(set) var prefillSeconds = 0.0
  public private(set) var decodeSeconds = 0.0

  /// Per chunk: the two functions and the state they share.
  private let prefillModels: [MLModel]
  private let decodeModels: [MLModel]
  private let states: [MLState]
  var dictionaryDraft: (@Sendable (String) -> String?)?
  var hasSentenceModels: Bool { !sentenceModels.isEmpty }
  private let sentenceModels: [(width: Int, model: MLModel)]
  private func treeModel(for count: Int) -> (width: Int, model: MLModel)? {
    if let fast, count <= fastWidth { return (fastWidth, fast) }
    return sentenceModels.first { count <= $0.width }
  }
  private let fast: MLModel?
  private var maxTreeWidth: Int { sentenceModels.last?.width ?? fastWidth }
  private var fastWidth: Int { fast == nil ? 0 : config.treeWidth ?? 0 }
  private let eos: Int32
  private let vocabSize: Int
  /// The tokens whose KV is in the prompt slots [0, cached.count).
  private var cached: [Int32] = []
  private var verificationHint: VerificationHint?
  private var fallbackRow: (prompt: [Int32], logits: [Float])?
  private(set) var verificationHits = 0
  private(set) var fallbackHits = 0
  private var draftStore = GenmaiDraftStore()
  // Input arrays, allocated once and overwritten before each call (the providers hold them).
  private let prefillIDs, prefillPos, prefillStart, prefillMask: MLMultiArray
  private let prefillInput: MLDictionaryFeatureProvider
  private let decodeTok, decodePos, decodePMask, decodeSMask: MLMultiArray
  /// Per decode step t: the inputs with `wsel` / `keep` placing the rows at slots t * B + r.
  private let decodeInputs: [MLDictionaryFeatureProvider]
  private let decodeSelections: [(wsel: MLMultiArray, keep: MLMultiArray)]

  private static let masked = Float16(-1e4)

  public static func load(directory: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) async throws
    -> GenmaiCoreMLModel
  {
    let start = Date()
    let configURL = directory.appending(path: configFileName)
    guard FileManager.default.fileExists(atPath: configURL.path) else { throw GenmaiError.missingFile(configURL) }
    let config = try JSONDecoder().decode(GenmaiCoreMLConfig.self, from: Data(contentsOf: configURL))
    guard config.format == GenmaiCoreMLConfig.supportedFormat else {
      throw GenmaiError.badModel("unsupported Core ML format \(config.format)")
    }
    var prefill: [MLModel] = []
    var decode: [MLModel] = []
    var fast: MLModel?
    var sentences = [(Int, MLModel)]()
    for name in config.packageNames {
      var modelURL = directory.appending(path: "\(name).mlmodelc")
      if !FileManager.default.fileExists(atPath: modelURL.path) {
        let package = directory.appending(path: "\(name).mlpackage")
        guard FileManager.default.fileExists(atPath: package.path) else { throw GenmaiError.missingFile(package) }
        modelURL = try await MLModel.compileModel(at: package)
      }
      func function(_ name: String) throws -> MLModel {
        let c = MLModelConfiguration()
        c.computeUnits = computeUnits
        c.functionName = name
        return try MLModel(contentsOf: modelURL, configuration: c)
      }
      prefill.append(try function("prefill"))
      decode.append(try function("decode"))
      if let width = config.treeWidth, width > 0, width <= config.promptSlots, config.packageNames.count == 1 {
        if let tree = try? function("tree"),
          tree.modelDescription.inputDescriptionsByName["ids"]?.multiArrayConstraint?.shape.map(\.intValue) == [
            1, width,
          ]
        {
          fast = tree
          for n in Set(config.sentenceWidths ?? []).sorted() where n > width && n <= config.promptSlots {
            if let m = try? function("tree\(n)"),
              m.modelDescription.inputDescriptionsByName["ids"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, n]
            {
              sentences.append((n, m))
            }
          }
        }
      }
    }
    let tokenizer = try GenmaiTokenizer(url: directory.appending(path: "tokenizer.json"))
    let modelConfig = try JSONDecoder().decode(
      GenmaiConfig.self, from: Data(contentsOf: directory.appending(path: "config.json")))
    return try GenmaiCoreMLModel(
      config: config, tokenizer: tokenizer, modelConfig: modelConfig, prefill: prefill, decode: decode, fast: fast,
      sentences: sentences,
      loadSeconds: Date().timeIntervalSince(start))
  }

  private init(
    config: GenmaiCoreMLConfig, tokenizer: GenmaiTokenizer, modelConfig: GenmaiConfig, prefill: [MLModel],
    decode: [MLModel], fast: MLModel?, sentences: [(Int, MLModel)],
    loadSeconds: Double
  ) throws {
    self.config = config
    self.tokenizer = tokenizer
    self.modelConfig = modelConfig
    self.vocabSize = modelConfig.vocabSize
    self.prefillModels = prefill
    self.decodeModels = decode
    self.fast = fast
    self.sentenceModels = sentences
    self.states = decode.map { $0.makeState() }
    self.eos = tokenizer.eosTokenID
    self.loadSeconds = loadSeconds
    let b = config.rows
    let c = config.prefillChunk
    let p = config.promptSlots
    let slots = config.outputSteps * b
    prefillIDs = try Self.array([1, c], .int32)
    prefillPos = try Self.array([1, c], .int32)
    prefillStart = try Self.array([1], .int32)
    prefillMask = try Self.array([c, p], .float16)
    prefillInput = try MLDictionaryFeatureProvider(dictionary: [
      "ids": prefillIDs, "pos": prefillPos, "start": prefillStart, "mask": prefillMask,
    ])
    decodeTok = try Self.array([b, 1], .int32)
    decodePos = try Self.array([1], .int32)
    decodePMask = try Self.array([1, p], .float16)
    decodeSMask = try Self.array([b, slots], .float16)
    var inputs: [MLDictionaryFeatureProvider] = []
    var selections: [(wsel: MLMultiArray, keep: MLMultiArray)] = []
    for t in 0..<config.outputSteps {
      var wsel = [Float16](repeating: 0, count: slots * b)
      var keep = [Float16](repeating: 1, count: slots)
      for r in 0..<b {
        wsel[(t * b + r) * b + r] = 1
        keep[t * b + r] = 0
      }
      let wselArray = try Self.array([slots, b], .float16)
      let keepArray = try Self.array([slots, 1], .float16)
      Self.write(wsel, to: wselArray)
      Self.write(keep, to: keepArray)
      selections.append((wselArray, keepArray))
      inputs.append(
        try MLDictionaryFeatureProvider(dictionary: [
          "tok": decodeTok, "pos": decodePos, "wsel": wselArray, "keep": keepArray, "pmask": decodePMask,
          "smask": decodeSMask,
        ]))
    }
    decodeInputs = inputs
    decodeSelections = selections
  }

  private static func array(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
    try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
  }

  // MLMultiArray exposes its storage only through raw pointers; these two copy whole contiguous arrays (allocated
  // by `array`, or model outputs) in and out of Swift arrays of the matching scalar type.
  private static func write<T>(_ scalars: [T], to a: MLMultiArray) {
    a.withUnsafeMutableBytes { dst, _ in
      scalars.withUnsafeBytes { src in dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(dst.count))) }
    }
  }

  private static func logitsArray(_ out: any MLFeatureProvider) throws -> MLMultiArray {
    guard let a = out.featureValue(for: "logp")?.multiArrayValue, a.dataType == .float32 else {
      throw GenmaiError.badModel("no float32 logp output")
    }
    return a
  }

  private static func logProbs(_ out: any MLFeatureProvider) throws -> [Float] {
    let a = try logitsArray(out)
    var res = [Float](repeating: 0, count: a.count)
    a.withUnsafeBytes { src in res.withUnsafeMutableBytes { $0.copyMemory(from: src) } }
    return res
  }

  public func clearPromptCache() {
    cached = []
    draftStore.clear()
    verificationHint = nil
    fallbackRow = nil
  }

  // MARK: - Model calls

  /// Makes the prompt slots hold the KV of `ids` (prefilling from the first token that differs from the cached
  /// prompt, or from `outputsFrom` if that is earlier) and returns the log-probs after the tokens at
  /// outputsFrom ..< ids.count (none without `outputsFrom`; then nothing is computed if the KV is already there).
  private func prefill(_ ids: [Int32], outputsFrom: Int? = nil) throws -> [[Float]] {
    let n = ids.count
    if outputsFrom == nil && cached.starts(with: ids) { return [] }
    let started = Date()
    defer { prefillSeconds += Date().timeIntervalSince(started) }
    let p = config.promptSlots
    let c = config.prefillChunk
    var common = 0
    while common < min(n, cached.count) && ids[common] == cached[common] { common += 1 }
    var s = min(common, outputsFrom ?? n)
    promptTokensReused += s
    promptTokensPrefilled += n - s
    cached = Array(ids.prefix(s))  // the slots from s on change below
    var rows: [[Float]] = []
    while s < n {
      // the last chunk ends at slot P at most; recomputing earlier slots writes the same values
      let s0 = min(s, p - c)
      var x = [Int32](repeating: 0, count: c)
      var pos = [Int32](repeating: 0, count: c)
      var mask = [Float16](repeating: Self.masked, count: c * p)
      for j in 0..<c {
        let slot = s0 + j
        if slot < n { x[j] = ids[slot] }
        pos[j] = Int32(slot)
        for k in 0...slot { mask[j * p + k] = 0 }
      }
      Self.write(x, to: prefillIDs)
      Self.write(pos, to: prefillPos)
      Self.write([Int32(s0)], to: prefillStart)
      Self.write(mask, to: prefillMask)
      let lp = try Self.logProbs(
        run(prefillModels, prefillInput) {
          ["hidden": $0, "start": self.prefillStart, "mask": self.prefillMask]
        })
      if let from = outputsFrom, max(s, from) < min(n, s0 + c) {
        for slot in max(s, from)..<min(n, s0 + c) {
          rows.append(Array(lp[((slot - s0) * vocabSize)..<((slot - s0 + 1) * vocabSize)]))
        }
      }
      s = s0 + c
    }
    cached = ids
    return rows
  }

  /// The log-prob of each token of `continuation` after `prompt` (prompt ids from `GenmaiPrompt.ids`); nil if they do
  /// not fit into the decoder's prompt (a long prompt keeps BOS + its tail first).
  public func logProbs(of continuation: [Int32], after prompt: [Int32]) throws -> [Float]? {
    let room = config.promptSlots - continuation.count
    guard !prompt.isEmpty, !continuation.isEmpty, room >= 2 else { return nil }
    let p = prompt.count > room ? [prompt[0]] + prompt.suffix(room - 1) : prompt
    // rows after the prompt's last token and each continuation token but the last
    let rows = try prefill(p + continuation, outputsFrom: p.count - 1)
    return zip(rows, continuation).map { $0[Int($1)] }
  }

  /// Recompute a small tree in one stateless pass. Nodes are ordered
  /// parent-first. Negative parent indices begin independent sequences.
  private func predictTree(_ model: MLModel, ids: [Int32], parents: [Int], width n: Int) throws
    -> any MLFeatureProvider
  {
    let tokens = try Self.array([1, n], .int32)
    let pos = try Self.array([1, n], .int32)
    let mask = try Self.array([n, n], .float16)
    var positions = [Int32](repeating: 0, count: n)
    var attention = [Float16](repeating: Self.masked, count: n * n)
    for i in 0..<n {
      attention[i * n + i] = 0
      guard i < parents.count else { continue }
      var j = parents[i]
      while j >= 0 {
        attention[i * n + j] = 0
        positions[i] += 1
        j = parents[j]
      }
    }
    Self.write(ids + Array(repeating: 0, count: n - ids.count), to: tokens)
    Self.write(positions, to: pos)
    Self.write(attention, to: mask)
    return try model.prediction(
      from: MLDictionaryFeatureProvider(dictionary: ["ids": tokens, "pos": pos, "mask": mask]))
  }

  /// Split a wide frontier across predictions as needed. A single path
  /// always fits because tree search is selected using the maximum length.
  private func treeLogits(prompt: [Int32], paths: [[Int32]], live: [Int]) throws -> [Float] {
    var logits = [Float](repeating: -.infinity, count: paths.count * vocabSize)
    let limit = maxTreeWidth
    var pending = live[...]
    while !pending.isEmpty {
      try Task.checkCancellation()
      var ids = prompt
      var parents = prompt.indices.map { $0 - 1 }
      var slots = [[Int32]: Int]()
      var leaves = [(Int, Int)]()
      while let i = pending.first {
        let path = paths[i]
        var prefix = path[...]
        while !prefix.isEmpty && slots[Array(prefix)] == nil { prefix = prefix.dropLast() }
        guard ids.count + path.count - prefix.count <= limit else { break }
        var parent = slots[Array(prefix)] ?? prompt.count - 1
        for k in prefix.count..<path.count {
          parents.append(parent)
          parent = ids.count
          slots[Array(path[...k])] = parent
          ids.append(path[k])
        }
        leaves.append((i, parent))
        pending = pending.dropFirst()
      }
      guard !leaves.isEmpty else { throw GenmaiError.badModel("tree path too long") }
      guard let tree = treeModel(for: ids.count) else { throw GenmaiError.badModel("tree unavailable") }
      let out = try predictTree(tree.model, ids: ids, parents: parents, width: tree.width)
      let a = try Self.logitsArray(out)
      a.withUnsafeBytes { bytes in
        let lp = bytes.bindMemory(to: Float.self)
        for (i, row) in leaves {
          logits.replaceSubrange(
            (i * vocabSize)..<((i + 1) * vocabSize), with: lp[(row * vocabSize)..<((row + 1) * vocabSize)])
        }
      }
    }
    return logits
  }

  /// Verify the dictionary's draft in parallel. A token is final only
  /// when every earlier token matches the input to the causal model.
  /// After the first difference, the rest are guesses for the next pass.
  func verifiedSentence(_ reading: String, context: String, options: GenmaiOptions) throws -> [GenmaiCandidate]? {
    guard !sentenceModels.isEmpty, !options.draft, options.minRatio == 0,
      options.beams == config.rows, reading.count > 8,
      let seed = dictionaryDraft?(reading), !seed.isEmpty
    else { return nil }
    let hint = dictionaryHint(reading)
    let prompt = GenmaiPrompt.ids(tokenizer, reading: reading, context: context, hint: hint)
    var draft = tokenizer.encode(seed)
    guard let largest = sentenceModels.last?.width, prompt.count + draft.count <= largest,
      let graph = lattice?(reading)
    else { return nil }
    let long = reading.count > options.chunk
    let medium = reading.count > options.chunk / 2
    let constraint = GenmaiConstraint(graph)
    // Verification revisits the same boundaries when correcting a draft.
    // Cache only within this lattice, including the final seed validation.
    typealias State = GenmaiConstraint.State
    var memo: [State: [Int: State]] = [:]
    func transitions(_ state: State) -> [Int: State] {
      if let cached = memo[state] { return cached }
      let choices = constraint.transitions(from: state, vocabulary: vocabulary, eos: Int(eos))
      memo[state] = choices
      return choices
    }
    var state: State = [0]
    var fixed = 0
    var score: Float = 0
    var margin: Float = .infinity
    var changes = [(gap: Float, slot: Int, id: Int32)]()
    let start = Date()
    defer { decodeSeconds += Date().timeIntervalSince(start) }
    var predicted: (tokens: [Int32], fork: Int, start: Int, width: Int, array: MLMultiArray)?
    for pass in 0..<(long ? 24 : medium ? 10 : 4) {
      try Task.checkCancellation()
      var ids = prompt + draft
      guard let tree = treeModel(for: ids.count) else { return nil }
      let array: MLMultiArray
      var rowShift = 0
      var fork = Int.max
      if let hit = predicted, hit.width == tree.width, hit.tokens == draft {
        // The normal pass independently produced exactly this path. Reuse
        // its logits from the same prompt, mask ancestry and model width.
        array = hit.array
        fork = hit.fork
        rowShift = hit.start - prompt.count - fork
        verificationHits += 1
        predicted = nil
      } else {
        predicted = nil
        var parents = ids.indices.map { $0 - 1 }
        let branch =
          pass == 0
          ? verificationHint?.branch(
            context: context, reading: reading, draft: draft, room: tree.width - ids.count) : nil
        let start = ids.count
        if let branch {
          for token in branch.tail {
            parents.append(ids.count == start ? prompt.count + branch.fork - 1 : ids.count - 1)
            ids.append(token)
          }
        }
        let output = try predictTree(tree.model, ids: ids, parents: parents, width: tree.width)
        decodeSteps += 1
        array = try Self.logitsArray(output)
        if let branch {
          predicted = (Array(draft.prefix(branch.fork)) + branch.tail, branch.fork, start, tree.width, array)
        }
      }
      var next = Array(draft.prefix(fixed))
      var done = false
      var original: [GenmaiConstraint.State] = []
      if medium {
        var cursor = state
        for id in draft.dropFirst(fixed) {
          guard let step = transitions(cursor)[Int(id)] else {
            break
          }
          original.append(step)
          cursor = step
        }
      }
      let base = fixed
      array.withUnsafeBytes { bytes in
        let lp = bytes.bindMemory(to: Float.self)
        var local = state
        for j in fixed...draft.count {
          let row = prompt.count - 1 + j + (j > fork ? rowShift : 0)
          let offset = row * vocabSize
          let choices = transitions(local)
          guard
            let id = choices.keys.max(by: {
              let a = lp[offset + $0]
              let b = lp[offset + $1]
              return a == b ? $0 > $1 : a < b
            }), let successor = choices[id]
          else { break }
          let token = Int32(id)
          if j == fixed && (token == eos || (j < draft.count && draft[j] == token)) {
            let best = lp[offset + id]
            score += best
            for (other, reach) in choices where other != id {
              let gap = best - lp[offset + other]
              margin = min(margin, gap)
              // An alternative ending at the same boundary can share the
              // entire remaining suffix without invalidating the reading.
              if token != eos && other != Int(eos) && successor.isSubset(of: reach) && gap < 12 {
                changes.append((gap, j, Int32(other)))
              }
            }
            if token == eos {
              done = true
              break
            }
            fixed += 1
            state = successor
          }
          if token == eos { break }
          local = successor
          next.append(token)
          // A replacement may take a different number of BPE tokens to
          // consume the same kana. Reuse the suffix at the matching boundary
          // instead of applying predictions at misaligned positions.
          if j >= fixed && j - base < original.count && local.isDisjoint(with: original[j - base]),
            let end = local.filter({ $0 <= constraint.end }).max(),
            let match = original.firstIndex(where: { $0.contains(end) }), match != j - base
          {
            next.append(contentsOf: draft.dropFirst(base + match + 1))
            break
          }
        }
      }
      if pass == 0 {
        verificationHint =
          !done && next != draft
          ? VerificationHint(context: context, reading: reading, original: draft, corrected: next) : nil
        // A failed verification can fall back to beam search. Its first
        // distribution depends only on the prompt, never on the draft.
        if treeModel(for: prompt.count)?.width == tree.width {
          let start = (prompt.count - 1) * vocabSize
          fallbackRow = (
            prompt,
            array.withUnsafeBytes {
              Array($0.bindMemory(to: Float.self)[start..<(start + vocabSize)])
            }
          )
        }
      }
      guard score.isFinite, score >= (medium ? -Float(reading.count) / 14 : -1),
        margin >= (long ? 0.05 : medium ? 0.15 : 1)
      else { return nil }
      draft = next
      if !done { continue }
      let text = tokenizer.decode(draft)
      guard !text.isEmpty, !text.contains("\n"), !text.contains("\u{fffd}") else { return nil }
      // Let the full beam resolve numeric expressions and competing names.
      if text != seed && !hint.isEmpty {
        if !medium
          || (text.count == seed.count && zip(text, seed).filter({ $0 != $1 }).count == 1
            && !text.hasSuffix(String(seed.suffix(4))))
        {
          return nil
        }
      }
      if text != seed && !long && text.contains(where: { $0.wholeNumberValue != nil && $0.isASCII }) { return nil }
      if !medium && margin < 2 && text.contains(where: \.isNumber) { return nil }
      var candidates = [GenmaiCandidate(text: text, score: Double(score))]
      var seen = Set([text])
      var alternatives = [String]()
      if medium && seed != text && abs(seed.count - text.count) <= 1 {
        var reachable: GenmaiConstraint.State = [0]
        for id in tokenizer.encode(seed) {
          guard let next = transitions(reachable)[Int(id)]
          else {
            reachable = []
            break
          }
          reachable = next
        }
        if reachable.contains(constraint.end) {
          alternatives.append(seed)
          seen.insert(seed)
        }
      }
      for change in changes.sorted(by: { ($0.gap, $0.slot, $0.id) < ($1.gap, $1.slot, $1.id) }) {
        var variant = draft
        variant[change.slot] = change.id
        let spelling = tokenizer.decode(variant)
        if !spelling.contains("\u{fffd}"), !spelling.isEmpty, seen.insert(spelling).inserted {
          alternatives.append(spelling)
        }
        if alternatives.count == min(long ? 2 : 4, options.beams - 1) { break }
      }
      let values = try scores(alternatives.map { conversionInput($0, reading: reading, context: context, hint: hint) })
      for (word, value) in zip(alternatives, values) {
        if let value, value.isFinite { candidates.append(GenmaiCandidate(text: word, score: value)) }
      }
      return GenmaiSearch.best(candidates, options.beams)
    }
    return nil
  }

  struct ScoringInput {
    let prompt: [Int32]
    let output: [Int32]
  }

  /// Pack independent teacher-forced paths into the prefill slots. Each token
  /// sees only itself and its ancestors, with the position it had on its path.
  /// The final target only consumes a logit and never needs a slot of its own.
  func scores(_ inputs: [ScoringInput]) throws -> [Double?] {
    struct Edge: Hashable {
      let parent: Int
      let token: Int32
    }
    let capacity = config.promptSlots
    let width = config.prefillChunk
    var nodes = [Edge]()
    var index = [Edge: Int]()
    var depths = [Int32]()
    var targets = [[(Int, Int)]]()
    var result = [Double?](repeating: nil, count: inputs.count)

    func flush() throws {
      guard !nodes.isEmpty else { return }
      let started = Date()
      defer { prefillSeconds += Date().timeIntervalSince(started) }
      defer {
        nodes.removeAll(keepingCapacity: true)
        depths.removeAll(keepingCapacity: true)
        targets.removeAll(keepingCapacity: true)
        index.removeAll(keepingCapacity: true)
      }
      func collect(_ out: any MLFeatureProvider, slots: Range<Int>, start: Int) throws {
        let a = try Self.logitsArray(out)
        a.withUnsafeBytes { bytes in
          let lp = bytes.bindMemory(to: Float.self)
          for slot in slots {
            for (i, token) in targets[slot] {
              result[i] = (result[i] ?? 0) + Double(lp[(slot - start) * vocabSize + token])
            }
          }
        }
      }
      promptTokensPrefilled += nodes.count
      if let tree = treeModel(for: nodes.count) {
        try Task.checkCancellation()
        let out = try predictTree(tree.model, ids: nodes.map(\.token), parents: nodes.map(\.parent), width: tree.width)
        try collect(out, slots: nodes.indices, start: 0)
        return
      }
      cached = []  // Packed slots no longer represent a single prompt.
      for base in stride(from: 0, to: nodes.count, by: width) {
        try Task.checkCancellation()
        let start = min(base, capacity - width)
        var ids = [Int32](repeating: 0, count: width)
        var positions = ids
        var mask = [Float16](repeating: Self.masked, count: width * capacity)
        for row in 0..<width {
          let slot = start + row
          guard slot < nodes.count else {
            mask[row * capacity + slot] = 0
            continue
          }
          ids[row] = nodes[slot].token
          positions[row] = depths[slot]
          var ancestor = slot
          while ancestor >= 0 {
            mask[row * capacity + ancestor] = 0
            ancestor = nodes[ancestor].parent
          }
        }
        Self.write(ids, to: prefillIDs)
        Self.write(positions, to: prefillPos)
        Self.write([Int32(start)], to: prefillStart)
        Self.write(mask, to: prefillMask)
        let out = try run(prefillModels, prefillInput) {
          ["hidden": $0, "start": self.prefillStart, "mask": self.prefillMask]
        }
        try collect(out, slots: base..<min(nodes.count, start + width), start: start)
      }
    }

    // Split small paths into stateless batches. Keep large paths together
    // on the stateful model so their long shared prefix is evaluated once.
    let largest = maxTreeWidth
    let limit = inputs.allSatisfy({ $0.prompt.count + $0.output.count <= largest }) ? largest : capacity
    for (i, input) in inputs.enumerated() {
      let room = capacity - input.output.count
      guard !input.prompt.isEmpty, !input.output.isEmpty, room >= 2 else { continue }
      let prompt = input.prompt.count > room ? [input.prompt[0]] + input.prompt.suffix(room - 1) : input.prompt
      let path = prompt + input.output.dropLast()
      if nodes.count + path.count > limit {
        var parent = -1
        for (offset, token) in path.enumerated() {
          guard let next = index[Edge(parent: parent, token: token)] else {
            if nodes.count + path.count - offset > limit { try flush() }
            break
          }
          parent = next
        }
      }
      var parent = -1
      for (depth, token) in path.enumerated() {
        let edge = Edge(parent: parent, token: token)
        if let slot = index[edge] {
          parent = slot
        } else {
          parent = nodes.count
          index[edge] = parent
          nodes.append(edge)
          depths.append(Int32(depth))
          targets.append([])
        }
        if depth >= prompt.count - 1 {
          targets[parent].append((i, Int(input.output[depth - prompt.count + 1])))
        }
      }
    }
    try flush()
    return result
  }

  /// One decode step of all rows; returns (B * V) log-probs.
  private func decode(_ toks: [Int32], position: Int, step: Int, smask: [Float16]) throws -> [Float] {
    let started = Date()
    defer { decodeSeconds += Date().timeIntervalSince(started) }
    decodeSteps += 1
    Self.write(toks, to: decodeTok)
    Self.write([Int32(position)], to: decodePos)
    Self.write(smask, to: decodeSMask)
    let selection = decodeSelections[step]
    return try Self.logProbs(
      run(decodeModels, decodeInputs[step]) {
        [
          "hidden": $0, "wsel": selection.wsel, "keep": selection.keep, "pmask": self.decodePMask,
          "smask": self.decodeSMask,
        ]
      })
  }

  /// Runs `models` (one per chunk, each with its state): the first on `input`, each later one on the previous
  /// one's `hidden` output (`next` builds its inputs).
  private func run(
    _ models: [MLModel], _ input: any MLFeatureProvider, next: (MLMultiArray) -> [String: MLMultiArray]
  ) throws -> any MLFeatureProvider {
    var out = try models[0].prediction(from: input, using: states[0])
    for k in models.indices.dropFirst() {
      guard let hidden = out.featureValue(for: "hidden")?.multiArrayValue else {
        throw GenmaiError.badModel("no hidden output in chunk \(k - 1)")
      }
      out = try models[k].prediction(
        from: try MLDictionaryFeatureProvider(dictionary: next(hidden).mapValues { MLFeatureValue(multiArray: $0) }),
        using: states[k])
    }
    return out
  }

  // MARK: - Beam search

  /// Independent beam searches for one reading under several left contexts. Returns, per context, the candidates
  /// (text, sum log-prob) best first; with `bound`, a context's list may miss candidates that cannot be among the
  /// best `bound.keep` of the batch. Throws `CancellationError` (checked between decode steps).
  ///
  /// Shared semantics (`GenmaiSearch`): max_new = 1.3 * reading + 8; prompts longer than the decoder's limit keep
  /// BOS + their tail; with `minRatio`, EOS is forbidden until the output has `minRatio * reading` tokens; with
  /// `draft`, the draft of each context (`GenmaiDraftStore`) is verified after its prompt and the longest prefix
  /// accepted by every context (`GenmaiDraftStore.accept`) starts all searches; a search stops once `beams`
  /// hypotheses ended; a single-context search stores its best output as the draft of its context (also when
  /// cancelled).
  public func genBatch(
    _ reading: String, contexts: [String], beams b: Int = 5, minRatio: Double = 0, reusePromptKV: Bool = true,
    draft: Bool = false, draftMargin: Float = 2, bound: GenmaiSearchBound? = nil
  ) throws -> [[GenmaiCandidate]] {
    try Task.checkCancellation()
    guard !contexts.isEmpty else { return [] }
    guard b <= config.rows else { throw GenmaiError.badModel("beam width \(b) > \(config.rows) rows") }
    if !reusePromptKV { cached = [] }
    let groupCount = contexts.count
    let maxNew = GenmaiSearch.maxNewTokens(reading)
    let minLen = Int(Double(reading.unicodeScalars.count) * minRatio)
    let hint = dictionaryHint(reading)
    let constraint =
      modelConfig.promptFormat == "zenzlc-dict1"
      ? lattice?(reading).map(GenmaiConstraint.init) : nil
    try Task.checkCancellation()
    let room = config.promptSlots - GenmaiPrompt.ids(tokenizer, reading: reading, context: "", hint: hint).count
    let draftTokens = contexts.map {
      draft && room > 0 ? draftStore.tokens(for: $0, maxNew: min(room + 2, maxNew)) : []
    }
    let prompts = zip(contexts, draftTokens).map { context, d in
      var ids = GenmaiPrompt.ids(tokenizer, reading: reading, context: context, hint: hint)
      // BOS + the prompt's tail, so that the prompt and its draft fit into the prompt slots
      let limit = config.promptSlots - d.count
      if ids.count > limit { ids = [ids[0]] + ids.suffix(limit - 1) }
      return ids
    }

    // Pick the execution path once per prompt. A cached draft must not
    // switch a short search from the stateless tree to the KV decoder.
    let limit = maxTreeWidth
    let useTree = prompts.map { $0.count + maxNew <= limit && maxNew <= limit / 2 }

    // Draft verification: the longest prefix accepted by every context starts all searches.
    var draftStates = Array(repeating: [GenmaiConstraint.State([0])], count: groupCount)
    var start = 0
    var prefixScores = [Float](repeating: 0, count: groupCount)
    var firstLogProbs: [[Float]?] = Array(repeating: nil, count: groupCount)
    if draftTokens.contains(where: { !$0.isEmpty }) {
      var sums: [[Float]] = []
      var rows: [[[Float]]] = []
      for g in 0..<groupCount {
        let ids = prompts[g] + draftTokens[g]
        let from = prompts[g].count - 1
        let r: [[Float]]
        if useTree[g], let tree = treeModel(for: ids.count) {
          let started = Date()
          let out = try predictTree(tree.model, ids: ids, parents: ids.indices.map { $0 - 1 }, width: tree.width)
          let a = try Self.logitsArray(out)
          r = a.withUnsafeBytes { bytes in
            let lp = bytes.bindMemory(to: Float.self)
            return (from..<ids.count).map { Array(lp[($0 * vocabSize)..<(($0 + 1) * vocabSize)]) }
          }
          promptTokensPrefilled += ids.count
          prefillSeconds += Date().timeIntervalSince(started)
        } else {
          r = try prefill(ids, outputsFrom: from)
        }
        sums.append(GenmaiDraftStore.accept(draftTokens[g], margin: draftMargin) { Self.top2(r[$0]) })
        rows.append(r)
        try Task.checkCancellation()
      }
      start = sums.map { $0.count - 1 }.min() ?? 0
      // A draft from a shorter reading can cease to be a legal prefix.
      if let constraint {
        for (g, tokens) in draftTokens.enumerated() {
          var state: GenmaiConstraint.State = [0]
          for i in 0..<start {
            let choices = constraint.transitions(from: state, vocabulary: vocabulary, eos: Int(eos))
            guard let next = choices[Int(tokens[i])] else {
              start = i
              break
            }
            state = next
            draftStates[g].append(next)
          }
        }
      }
      for g in 0..<groupCount {
        prefixScores[g] = sums[g][start]
        firstLogProbs[g] = rows[g][start]
      }
      draftTokensAccepted += start * groupCount
    }

    var results: [[GenmaiCandidate]] = []
    var collected: [GenmaiCandidate] = []  // the batch's candidates as full texts (with `bound`)
    for g in 0..<groupCount {
      let offset = bound?.offsets[g] ?? 0
      let floor = bound?.floor(collected) ?? -.infinity
      if offset < floor {  // its continuations score lower still
        results.append([])
        continue
      }
      let res = try search(
        prompt: prompts[g], accepted: Array(draftTokens[g].prefix(start)), firstLogProbs: firstLogProbs[g],
        prefixScore: prefixScores[g], beams: b, maxNew: maxNew, minLen: minLen, offset: offset, floor: floor,
        draftContext: groupCount == 1 ? contexts[0] : nil, constraint: constraint,
        initial: constraint == nil ? [] : draftStates[g][start], useTree: useTree[g])
      results.append(res)
      if let bound {
        collected += res.map { GenmaiCandidate(text: bound.prefixes[g] + $0.text, score: offset + $0.score) }
      }
    }
    return results
  }

  /// The best token and log-prob of a row, and the second best log-prob.
  private static func top2(_ row: [Float]) -> (best: (token: Int32, logp: Float), second: Float) {
    var best = (token: Int32(0), logp: -Float.infinity)
    var second = -Float.infinity
    for (i, x) in row.enumerated() {
      if x > best.logp {
        second = best.logp
        best = (Int32(i), x)
      } else if x > second {
        second = x
      }
    }
    return (best, second)
  }

  /// One context's search after `prompt` and the `accepted` draft tokens (`firstLogProbs`: the log-probs after
  /// them if the draft verification computed them). The search stops early once every live row's score + `offset`
  /// is below `floor`. With `draftContext`, its best output becomes the draft of that context (also when
  /// cancelled).
  private func search(
    prompt: [Int32], accepted: [Int32], firstLogProbs: [Float]?, prefixScore: Float, beams b: Int, maxNew: Int,
    minLen: Int, offset: Double, floor: Double, draftContext: String?, constraint: GenmaiConstraint?,
    initial: GenmaiConstraint.State, useTree: Bool
  ) throws -> [GenmaiCandidate] {
    let rows = config.rows
    let steps = config.outputSteps
    let start = accepted.count
    let ids = prompt + accepted
    var lp: [Float]
    if let firstLogProbs {
      if !useTree { _ = try prefill(ids) }
      lp = firstLogProbs
    } else if useTree, let row = fallbackRow, row.prompt == ids {
      lp = row.logits
      fallbackHits += 1
      fallbackRow = nil
    } else if useTree {
      let started = Date()
      lp = try treeLogits(prompt: ids, paths: [[]], live: [0])
      prefillSeconds += Date().timeIntervalSince(started)
      promptTokensPrefilled += ids.count
    } else {
      lp = try prefill(ids, outputsFrom: ids.count - 1)[0]
    }
    Self.write((0..<config.promptSlots).map { $0 < ids.count ? Float16(0) : Self.masked }, to: decodePMask)
    if minLen > 0 && start + 1 < minLen { lp[Int(eos)] = -.infinity }

    var toks = [Int32](repeating: 0, count: rows)
    var scores = [Float](repeating: -.infinity, count: rows)
    var positions = [GenmaiConstraint.State](repeating: [], count: rows)
    let first = constraint?.transitions(from: initial, vocabulary: vocabulary, eos: Int(eos))
    if let first {
      for id in lp.indices where first[id] == nil { lp[id] = -.infinity }
    }
    for (i, t) in Self.topK(lp, b).enumerated() where lp[t].isFinite {
      if let first { positions[i] = first[t] ?? [] }
      toks[i] = Int32(t)
      scores[i] = lp[t] + prefixScore
    }
    var seqs: [[Int32]] = toks.map { accepted + [$0] }
    var history: [[Int]] = Array(repeating: [], count: rows)  // output slots of each row's earlier tokens
    var done: [(seq: [Int32], score: Float)] = (0..<b).compactMap {
      toks[$0] == eos && scores[$0].isFinite ? (seqs[$0], scores[$0]) : nil
    }
    defer {
      if let draftContext {
        draftStore.store(draftContext, GenmaiSearch.bestSequence(done: done, seqs: seqs, eos: eos))
      }
    }

    for i in start..<max(start, maxNew - 1) {
      if done.count >= b { break }
      let live = (0..<rows).filter { scores[$0].isFinite && toks[$0] != eos }
      if live.allSatisfy({ offset + Double(scores[$0]) < floor }) { break }
      try Task.checkCancellation()
      let step = i - start
      guard step < steps else { break }  // output slots exhausted
      let out: [Float]
      let base = step * rows
      if useTree {
        let started = Date()
        out = try treeLogits(prompt: prompt, paths: seqs, live: live)
        decodeSteps += 1
        decodeSeconds += Date().timeIntervalSince(started)
      } else {
        var smask = [Float16](repeating: Self.masked, count: rows * steps * rows)
        for r in 0..<rows {
          for k in history[r] { smask[r * steps * rows + k] = 0 }
          smask[r * steps * rows + base + r] = 0
        }
        out = try decode(toks, position: prompt.count + i, step: step, smask: smask)
      }
      let banEOS = i + 2 < minLen
      var best: [(score: Float, index: Int)] = []
      var transitions = [[Int: GenmaiConstraint.State]](repeating: [:], count: rows)
      for r in live {
        func consider(_ v: Int) {
          if banEOS && v == Int(eos) { return }
          let s = scores[r] + out[r * vocabSize + v]
          if best.count < b || s > best[best.count - 1].score {
            let at = best.firstIndex { s > $0.score } ?? best.count
            best.insert((s, r * vocabSize + v), at: at)
            if best.count > b { best.removeLast() }
          }
        }
        if let constraint {
          let choices = constraint.transitions(from: positions[r], vocabulary: vocabulary, eos: Int(eos))
          transitions[r] = choices
          // Preserve the unconstrained search's token-id tie break.
          for v in choices.keys.sorted() where v >= 0 && v < vocabSize { consider(v) }
        } else {
          for v in 0..<vocabSize { consider(v) }
        }
      }
      var newToks = [Int32](repeating: 0, count: rows)
      var newScores = [Float](repeating: -.infinity, count: rows)
      var newSeqs: [[Int32]] = Array(repeating: [], count: rows)
      var newHistory: [[Int]] = Array(repeating: [], count: rows)
      for (j, c) in best.enumerated() {
        let src = c.index / vocabSize
        newToks[j] = Int32(c.index % vocabSize)
        if constraint != nil { positions[j] = transitions[src][Int(newToks[j])] ?? [] }
        newScores[j] = c.score
        newSeqs[j] = seqs[src] + [newToks[j]]
        newHistory[j] = history[src] + [base + src]
      }
      (toks, scores, seqs, history) = (newToks, newScores, newSeqs, newHistory)
      for j in 0..<b where toks[j] == eos && scores[j].isFinite {
        done.append((seqs[j], scores[j]))
      }
    }
    // At the step limit a live beam may still be inside a word or a UTF-8 scalar.
    if let constraint {
      for r in 0..<b where !positions[r].contains(constraint.end) { scores[r] = -.infinity }
    }
    return GenmaiSearch.candidates(
      done: done, seqs: seqs, scores: scores, beams: b, eos: eos, tokenizer: tokenizer)
  }

  /// Indices of the `k` largest values, largest first.
  private static func topK(_ a: [Float], _ k: Int) -> [Int] {
    var best: [Int] = []
    for (i, x) in a.enumerated() where best.count < k || x > a[best[best.count - 1]] {
      let at = best.firstIndex { x > a[$0] } ?? best.count
      best.insert(i, at: at)
      if best.count > k { best.removeLast() }
    }
    return best
  }
}
