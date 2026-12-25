import Foundation
import Testing

@testable import GenmaiAI

@Suite struct GenmaiSearchTests {
  @Test func verificationPredictionRequiresMatchingContextAndSpareSlots() {
    let hint = VerificationHint(context: "朝", reading: "あめ", original: [1, 2, 3], corrected: [1, 5, 3])
    let branch = hint.branch(context: "朝", reading: "あめが", draft: [1, 2, 4, 6], room: 3)
    #expect(branch?.fork == 1)
    #expect(branch?.tail == [5, 4, 6])
    #expect(hint.branch(context: "夕", reading: "あめが", draft: [1, 2, 3], room: 3) == nil)
    #expect(hint.branch(context: "朝", reading: "あき", draft: [1, 2, 3], room: 3) == nil)
    #expect(hint.branch(context: "朝", reading: "あめが", draft: [1, 2, 4, 6], room: 2) == nil)
  }

  @Test func draftAcceptance() {
    // rows: (best token, its log-prob, second best log-prob) after the prompt and after each draft token
    let rows: [(Int32, Float, Float)] = [(7, -0.1, -3.0), (8, -0.2, -2.5), (9, -0.5, -1.0), (4, -0.1, -5)]
    let top2 = { (a: Int) in (best: (token: rows[a].0, logp: rows[a].1), second: rows[a].2) }
    // the third token's margin is 0.5 < 2: two accepted
    #expect(GenmaiDraftStore.accept([7, 8, 9, 4], margin: 2, top2: top2) == [0, -0.1, -0.3])
    #expect(GenmaiDraftStore.accept([7, 8, 9, 4], margin: 0.5, top2: top2).count == 5)
    #expect(GenmaiDraftStore.accept([7, 5], margin: 2, top2: top2) == [0, -0.1])  // 5 is not the argmax
    #expect(GenmaiDraftStore.accept([], margin: 2, top2: top2) == [0])
  }

  @Test func draftStore() {
    var s = GenmaiDraftStore()
    s.store("a", [1, 2, 3])
    s.store("b", [4])
    s.store("a", [5, 6])
    #expect(s.tokens(for: "a", maxNew: 10) == [5, 6])
    #expect(s.tokens(for: "a", maxNew: 3) == [5])  // at most maxNew - 2
    #expect(s.tokens(for: "c", maxNew: 10) == [])
    s.store("b", [])
    #expect(s.tokens(for: "b", maxNew: 10) == [])
    for i in 0..<(GenmaiDraftStore.maxDrafts + 1) { s.store("x\(i)", [1]) }
    #expect(s.tokens(for: "a", maxNew: 10) == [])  // the oldest was dropped
  }

  @Test func bestAndFloor() {
    let c = [
      GenmaiCandidate(text: "x", score: -1), GenmaiCandidate(text: "y", score: -2),
      GenmaiCandidate(text: "x", score: -0.5), GenmaiCandidate(text: "z", score: -3),
    ]
    #expect(GenmaiSearch.best(c, 2) == [c[2], c[1]])
    let bound = GenmaiSearchBound(prefixes: [], offsets: [], keep: 3)
    #expect(bound.floor(c) == -3)  // distinct texts x, y, z
    #expect(bound.floor(Array(c.prefix(3))) == -.infinity)  // only two distinct texts
  }
}

/// Core ML decoder tests: they need a Core ML model directory in $GENMAI_COREML_MODEL_DIR (genmai.mlpackage or
/// genmai.mlmodelc, genmai_coreml.json, tokenizer.json, config.json) and are skipped without it.
@Suite(
  .enabled(
    if: GenmaiTestPaths.modelAvailable, "genmai model dir (GENMAI_MODEL_DIR or the IME model directory) is missing"))
struct GenmaiCoreMLModelTests {
  @Test func convertsAndTheBoundKeepsTheResult() async throws {
    let dir = GenmaiTestPaths.modelDirectory
    let m = try await GenmaiCoreMLModel.load(directory: dir)
    let r = try m.convert("きょうははやめにかえります")
    #expect(r.first?.text == "今日は早めに帰ります")
    // a two-chunk reading: extend with the bound (the default) = the unbounded batch merged by hand
    let reading = String(repeating: "あしたはあめがふるそうです、", count: 2) + "かさをもっていきます。"
    let parts = GenmaiSearch.split(reading, chunk: 20)
    #expect(parts.count > 1)
    var hyps = [GenmaiCandidate(text: "", score: 0)]
    for p in parts.dropLast() { hyps = try m.extend(hyps, part: p, options: GenmaiOptions(chunk: 20)) }
    let bounded = try m.extend(hyps, part: parts[parts.count - 1], options: GenmaiOptions(chunk: 20))
    let outs = try m.genBatch(
      parts[parts.count - 1], contexts: hyps.map(\.text), beams: 4, bound: nil)
    var all: [GenmaiCandidate] = []
    for (h, o) in zip(hyps, outs) {
      all += o.map { GenmaiCandidate(text: h.text + $0.text, score: h.score + $0.score) }
    }
    // (the prompts are prefilled in other chunks: equal up to fp16 rounding)
    let expected = GenmaiSearch.best(all, 5)
    #expect(bounded.map(\.text) == expected.map(\.text))
    for (x, y) in zip(bounded, expected) { #expect(abs(x.score - y.score) < 0.05) }
  }

  /// The score of a text equals its score as a candidate of the beam search (up to fp16 rounding).
  @Test func scoreMatchesTheSearch() async throws {
    let dir = GenmaiTestPaths.modelDirectory
    let m = try await GenmaiCoreMLModel.load(directory: dir)
    let r = try m.convert("きょうははやめにかえります", context: "あ")
    for x in r {
      let s = try #require(try m.score(x.text, reading: "きょうははやめにかえります", context: "あ"))
      #expect(abs(x.score - s) < 0.1, "\(x.text): \(x.score) vs. \(s)")
    }
  }

  @Test func packedScoresMatchIndependentPaths() async throws {
    let model = try await GenmaiCoreMLModel.load(directory: GenmaiTestPaths.modelDirectory)
    let prompt = GenmaiPrompt.ids(model.tokenizer, reading: "きしゃ", context: "新聞社の")
    let paths = ["記者", "汽車", "記者", "帰社"].map {
      GenmaiCoreMLModel.ScoringInput(prompt: prompt, output: model.tokenizer.encode($0) + [model.tokenizer.eosTokenID])
    }
    let other = GenmaiCoreMLModel.ScoringInput(
      prompt: GenmaiPrompt.ids(model.tokenizer, reading: "きしゃ", context: "駅に着いた"),
      output: paths[1].output)
    let long = GenmaiCoreMLModel.ScoringInput(
      prompt: Array(repeating: model.tokenizer.bosTokenID, count: model.config.promptSlots + 1), output: paths[0].output
    )
    for batch in [paths + [other], [long, other] + paths + [long]] {
      let scores = try model.scores(batch)
      for (input, score) in zip(batch, scores) {
        let expected = try #require(try model.logProbs(of: input.output, after: input.prompt))
        let actual = try #require(score)
        #expect(abs(actual - expected.reduce(0.0) { $0 + Double($1) }) < 0.1)
      }
    }
    let empty = GenmaiCoreMLModel.ScoringInput(prompt: prompt, output: [])
    #expect(try model.scores([empty]) == [nil])
  }

  @Test func verifiedDraftRespectsLatticeAndFallsBack() async throws {
    let model = try await GenmaiCoreMLModel.load(directory: GenmaiTestPaths.modelDirectory)
    guard model.config.sentenceWidths != nil else { return }
    let reading = "きょうはいいてんきですね"
    let text = "今日はいい天気ですね"
    let options = GenmaiOptions(beams: model.config.rows)
    model.lattice = { key in
      var edges = [[(end: Int, text: String)]](repeating: [], count: key.count)
      edges[0] = [(key.count, text)]
      return edges
    }
    model.dictionaryDraft = { _ in text }
    let candidates = try model.convert(reading, options: options)
    #expect(candidates.map(\.text) == [text])
    model.dictionaryDraft = { _ in "晴天" }
    #expect(try model.convert(reading, options: options).map(\.text) == [text])
    model.dictionaryDraft = nil
    #expect(try model.verifiedSentence(reading, context: "", options: options) == nil)
  }

  @Test func reuseMatchesColdVerificationAndBeamSearch() async throws {
    let model = try await GenmaiCoreMLModel.load(directory: GenmaiTestPaths.modelDirectory)
    guard model.hasSentenceModels else { return }
    let options = GenmaiOptions(beams: model.config.rows)
    let reading = "きょうはいいてんきですね"
    let text = "今日はいい天気ですね"
    model.lattice = { key in
      var edges = [[(end: Int, text: String)]](repeating: [], count: key.count)
      edges[0] = [(key.count, text)]
      return edges
    }
    // A forced correction at the last token is predicted on the next call.
    let ids = model.tokenizer.encode(text)
    let seed = try #require(
      ["よ", "な", "か", "が", "の", "。"].map { String(text.dropLast()) + $0 }.first {
        let tokens = model.tokenizer.encode($0)
        return tokens.count == ids.count && tokens.dropLast() == ids.dropLast()
      })
    model.dictionaryDraft = { _ in seed }
    let cold = try model.verifiedSentence(reading, context: "", options: options)
    let warm = try model.verifiedSentence(reading, context: "", options: options)
    #expect(cold?.first?.text == text)
    #expect(warm == cold)
    #expect(model.verificationHits == 1)
    let beam = try model.genBatch(reading, contexts: [""], beams: options.beams)
    #expect(model.fallbackHits == 1)
    model.clearPromptCache()
    #expect(try model.genBatch(reading, contexts: [""], beams: options.beams) == beam)
    #expect(model.fallbackHits == 1)
  }

  @Test func draftsAreVerified() async throws {
    let dir = GenmaiTestPaths.modelDirectory
    let m = try await GenmaiCoreMLModel.load(directory: dir)
    let opt = GenmaiOptions(draft: true)
    let plain = try m.convert("きょうはいいてんきですね")
    _ = try m.convert("きょうはいいてんきですね", options: opt)  // stores the draft
    let steps = m.decodeSteps
    let drafted = try m.convert("きょうはいいてんきですね", options: opt)
    #expect(m.draftTokensAccepted > 0)
    #expect(m.decodeSteps - steps < 5)
    #expect(drafted.first?.text == plain.first?.text)
  }
}

@Suite struct GenmaiConstraintTests {
  @Test func splitScalarsCrossWordTokensAndAmbiguousReadings() throws {
    let graph = GenmaiConstraint([[(1, "西"), (2, "西"), (2, "西神吉")], [(2, "換気")]])
    var trie = GenmaiTokenTrie()
    let bytes = Array("西".utf8)
    trie.insert([bytes[0]], id: 1)
    trie.insert(Array(bytes.dropFirst()), id: 2)
    trie.insert(Array("西換気".utf8), id: 3)
    trie.insert(Array("西関東".utf8), id: 4)
    trie.insert(Array("換気".utf8), id: 5)
    trie.insert(Array("神吉".utf8), id: 6)
    func choices(_ state: GenmaiConstraint.State) -> [Int: GenmaiConstraint.State] {
      graph.transitions(from: state, vocabulary: trie, eos: 0)
    }
    let first = choices([0])
    #expect(Set(first.keys) == [1, 3])
    let partial = choices(try #require(first[1]))
    #expect(Set(partial.keys) == [2])
    let afterWest = choices(try #require(partial[2]))
    #expect(Set(afterWest.keys) == [0, 5, 6])
    #expect(Set(choices(try #require(first[3])).keys) == [0])
  }

  @Test(.enabled(if: GenmaiTestPaths.modelAvailable))
  func contextRankingPreservesTheCandidatePool() async throws {
    let model = try await GenmaiCoreMLModel.load(directory: GenmaiTestPaths.modelDirectory)
    guard model.modelConfig.promptFormat == "zenzlc-dict1", let lm = model.modelConfig.selfLM else { return }
    let texts = ["汽車", "帰社", "貴社", "喜捨", "記者", "きしゃ"]
    let left = "新聞社の"
    #expect(try model.rankInContext(texts, reading: "きしゃ", context: "  ") == texts)
    #expect(try model.rankInContext(["記者"], reading: "きしゃ", context: left) == ["記者"])
    let long = String(repeating: "あ", count: lm.contextCharacters / 2 + 1)
    #expect(try model.rankInContext(texts, reading: long, context: left) == texts)
    let result = try model.rankInContext(texts, reading: "きしゃ", context: left)
    #expect(result.sorted() == texts.sorted())
    #expect(result.first == "記者")
    #expect(result.last == texts.last)
  }

  @Test(.enabled(if: GenmaiTestPaths.modelAvailable))
  func beamAndDraftMustFollowTheCurrentLattice() async throws {
    let model = try await GenmaiCoreMLModel.load(directory: GenmaiTestPaths.modelDirectory)
    guard model.modelConfig.promptFormat == "zenzlc-dict1" else { return }
    let reading = "きょうはいいてんきですね"
    let fast = GenmaiOptions(beams: 2, draft: true, draftMargin: 0)
    _ = try model.convert(reading, options: fast)
    // Deliberately exclude the model's usual top result, including its first token.
    model.lattice = { _ in [[(1, "猫")], [(2, "犬")]] }
    for options in [fast, GenmaiOptions()] {
      let results = try model.convert(reading, options: options)
      #expect(results.map(\.text) == ["猫犬"])
    }
  }
}
