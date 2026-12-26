import Foundation
import Testing

@testable import GenmaiAI

@Suite struct GenmaiTests {
  @Test func wordKeysMatchCheckpoint() {
    #expect(WordKey.code("公園") == 1_234_250_698_978_498)
    #expect(WordKey.code("") == 1_369_827_273_304_057)
    #expect(WordKey.code(String(repeating: "a", count: 150)) == 1_165_306_118_134_978)
  }

  @Test func lexicalTokens() {
    #expect(LexicalTable.tokens("山の大学での") == [0x5927_5b66, 0x5c71, 0, 0, 0])
    #expect(LexicalTable.tokens("") == [0, 0, 0, 0, 0])
  }

  @Test func latticeRetainsAmbiguousWordBoundaries() {
    let lattice = Lattice(children: [[12: 2], [:], [13: 3], [:]], endings: [[], [], [1], [1]], final: 1)
    let next = lattice.transitions([0])[12] ?? []
    #expect(next == [1, 2])
    #expect(Set(lattice.transitions(next).keys) == [3, 13])
  }
  @Test func draftMustFollowCurrentDictionary() throws {
    guard let path = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] else { return }
    let decoder = try TreeDecoder(path, gpu: false)
    let prompt: [Int32] = [2, 5]
    let graph = Lattice(children: [[11: 1], [12: 2], [:]], endings: [[], [], []], final: 2)
    let draft = DraftSearch(graph: graph, prompt: prompt, decoder: decoder, width: 10)
    let result = try #require(try draft.generate([10, 12, 13])?.first)
    let regular = try #require(try decoder.search(prompt, graph, 4, 8).first)
    #expect(result.0 == [11, 12])
    #expect(result.0 == regular.tokens)
    #expect(abs(result.1 - regular.score) < 0.5)
    let empty = Lattice(children: [[:], [:]], endings: [[], []], final: 1)
    #expect(try DraftSearch(graph: empty, prompt: prompt, decoder: decoder, width: 10).generate([11]) == nil)
  }

  @Test func longestTreeAfterOtherFunctions() throws {
    guard let path = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] else { return }
    let decoder = try TreeDecoder(path, gpu: false)
    try decoder.prepare()
    // All positions except the last are fed to the decoder. Exercise
    // the entire 1024-node path, then switch back to a small function.
    let sequence: [Int32] = [2] + (0..<1023).map { Int32(5 + ($0 * 37) % 5900) } + [3]
    let result = try decoder.score([sequence], [1024])
    #expect(result.count == 1)
    #expect(result.first?.isFinite == true)
    let short = try decoder.score([[2, 10, 3]], [1])
    #expect(short.first?.isFinite == true)
  }

  @Test func treeRescoringKeepsBranchesSeparate() throws {
    guard let path = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] else { return }
    let decoder = try TreeDecoder(path, gpu: false)
    let inputs: [[Int32]] = [[2, 41, 99, 3], [2, 42, 99, 3], [2, 41, 99, 3]]
    let scores = try decoder.score(inputs, [1, 1, 1])
    #expect(scores[0] == scores[2])
    for (i, input) in inputs.enumerated() {
      let independent = try decoder.score([input], [1])
      #expect(abs(independent[0] - scores[i]) < 0.1)
    }
  }

  @Test func independentEditsRespectCombinedScoreBudget() {
    let h: Scores = [("山と川", 0), ("やまと川", -1), ("山とかわ", -3), ("山と河", -4)]
    #expect(Hybrid.variants(h) == ["やまとかわ"])
  }

  @Test func packedInput() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let vocab = [(UInt64(0x5c71) << 37) | 4]
    try vocab.withUnsafeBytes { try Data($0).write(to: dir.appending(path: "vocab.bin")) }
    let v = try CharacterVocabulary(directory: dir)
    let row = v.pack("𠮷", "やま", "山")
    #expect(row.ids == [2, 1, 4, 3, 1, 1, 3])
    #expect(row.boundary == 2)
    let long = String(repeating: "山", count: 80)
    #expect(v.pack(long, long, long).ids.count == 64)
    #expect(v.pack(long, long, long).boundary == 25)
  }
}
