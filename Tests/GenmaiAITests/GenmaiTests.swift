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

  @Test func chunkLimitAndNoReadingLoss() {
    let compound = String(repeating: "あ", count: 15) + "とうきょうえき"
    let chunks = GenmaiConverter.split(compound, boundaries: [15, 22])
    #expect(chunks.last == "とうきょうえき")
    for reading in [
      "", String(repeating: "あ", count: 67), "あしたのかいぎはごごさんじからにへんこうになりました", "こうえん。" + String(repeating: "よ", count: 21),
    ] {
      let parts = GenmaiConverter.split(reading)
      #expect(parts.joined() == reading)
      #expect(parts.allSatisfy { (1...19).contains($0.unicodeScalars.count) })
    }
  }

  @Test func packedInput() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let vocab = "[PAD]\n[UNK]\n[CLS]\n[SEP]\n山\n" + String(repeating: "a\n", count: 6925)
    try Data(vocab.utf8).write(to: dir.appending(path: "vocab.txt"))
    let v = try CharacterVocabulary(directory: dir)
    let row = v.pack("𠮷", "やま", "山")
    #expect(row.ids == [2, 1, 4, 3, 1, 1, 3])
    #expect(row.boundary == 2)
    let long = String(repeating: "山", count: 80)
    #expect(v.pack(long, long, long).ids.count == 64)
    #expect(v.pack(long, long, long).boundary == 25)
    #expect(throws: (any Error).self) { try RankConfig(directory: dir) }
  }
}
