import Foundation
import GenmaiCore
import Testing

@testable import GenmaiClient

private let sharedScorer: AIDictionaryScorer? = {
  guard FileManager.default.fileExists(atPath: OssDataManager.defaultDataPath) else { return nil }
  return try? AIDictionaryScorer(dataManager: OssDataManager.create())
}()

@Suite struct AIDictionaryScorerSkeletonTests {
  @Test func kanaSkeleton() {
    #expect(AIDictionaryScorer.kanaSkeleton("西神吉に行ってきました。") == "にってきました。")
    #expect(AIDictionaryScorer.kanaSkeleton("晩ご飯") != AIDictionaryScorer.kanaSkeleton("晩ごはん"))
  }
}

/// A user dictionary with one word.
private final class OneWordDictionary: DictionaryInterface {
  let token: Token
  init(_ token: Token) { self.token = token }
  func lookupPrefix(_ key: String, callback: any DictionaryCallback) {
    if key.hasPrefix(token.key) { _ = callback.onToken(token.key, token.key, token) }
  }
  func lookupPrefix(_ key: String, options: ConversionOptions, callback: any DictionaryCallback) {
    lookupPrefix(key, callback: callback)
  }
}

@Suite(.enabled(if: sharedScorer != nil, "Data/genmai.data is missing (run Tools/build_data.sh)"))
struct AIDictionaryScorerTests {
  let scorer: AIDictionaryScorer

  init() throws {
    scorer = try #require(sharedScorer)
  }

  @Test func neutralSuruRespectsContext() {
    #expect(scorer.preferredSpelling(reading: "へんしんするとしたら", over: "変身するとしたら", context: "") == "返信するとしたら")
    #expect(scorer.preferredSpelling(reading: "へんしんするとしたら", over: "変身するとしたら", context: "ヒーローに") == nil)
    #expect(scorer.preferredSpelling(reading: "へんしんべると", over: "変身ベルト", context: "") == nil)
  }

  @Test func preferWholeHeadwordsOverFragments() {
    #expect(scorer.preferredSpelling(reading: "いっせきにちょう", over: "一席二丁", context: "") == "一石二鳥")
    #expect(scorer.preferredSpelling(reading: "いっせきにちょう", over: "一石二鳥", context: "") == nil)
    #expect(scorer.preferredSpelling(reading: "きしゃ", over: "記者", context: "新聞の") == nil)
    #expect(scorer.preferredSpelling(reading: "びーびーしーの", over: "ビービーシーの", context: "") == "BBCの")
    #expect(scorer.preferredSpelling(reading: "ばすけっとぼーる", over: "バスケットボール", context: "") == nil)
  }

  @Test func prefixedNounsPreserveTheStem() throws {
    #expect(scorer.preferredSpelling(reading: "かがくしゅう", over: "科学習", context: "") == "過学習")
    #expect(scorer.preferredSpelling(reading: "かがくしゅうしている", over: "か学習している", context: "") == "過学習している")
    #expect(scorer.preferredSpelling(reading: "かしゅうちゅう", over: "歌集中", context: "") == "過集中")
    #expect(scorer.preferredSpelling(reading: "かがくしゅう", over: "化学臭", context: "強い") == nil)
    #expect(scorer.preferredSpelling(reading: "かがくしゅう", over: "か学習", context: "何") == nil)
    #expect(scorer.preferredSpelling(reading: "ごにゅうりょく", over: "ご入力", context: "") == nil)
    let word = Token(
      key: "かがくしゅう", value: "科額集", cost: 5000, lid: 1851, rid: 1851, attributes: Token.Attribute.userDictionary)
    let personal = try AIDictionaryScorer(dataManager: OssDataManager.create(), userDictionary: OneWordDictionary(word))
    #expect(personal.preferredSpelling(reading: word.key, over: "科学習", context: "") == nil)
  }

  @Test func nbestAndNumbers() {
    let pool = scorer.candidates("こうえん")
    #expect(pool.count <= 32)
    #expect(Set(pool.map(\.text)).count == pool.count)
    #expect(pool.map(\.cost) == pool.map(\.cost).sorted())
    #expect(pool.contains { $0.text == "公園" })
    #expect(pool.contains { $0.text == "講演" })
    #expect(scorer.candidates("").isEmpty)
    #expect(scorer.candidates("さんぜんえん").contains { $0.text == "3000円" })
    var numbers = Set<String>()
    SpokenNumbers.enumerate("いちまんにせん") { _, value in numbers.insert(value) }
    #expect(numbers.contains("12000"))
  }

  @Test func costs() throws {
    // a word of the dictionary is cheaper than an invented spelling of the same reading
    let known = try #require(scorer.cost("日下部町", reading: "くさかべちょう"))
    let invented = try #require(scorer.cost("草壁町", reading: "くさかべちょう"))
    #expect(known < invented)
    #expect(scorer.cost("今日は", reading: "きょうは") != nil)
    #expect(scorer.cost("今日は", reading: "あしたは") == nil)
  }

  @Test func bestPath() throws {
    let path = try #require(scorer.bestPath("くさかべちょうにいきました"))
    #expect(path.text == "日下部町に行きました")
    #expect(path.properNouns.map(\.surface).contains("日下部町"))
    #expect(scorer.bestPath("") == nil)
  }

  /// A user dictionary word is proposed like a proper noun, whatever its part of speech.
  @Test func userDictionaryWordsAreProposed() throws {
    let word = Token(
      key: "ぽにょまる", value: "穂仁与丸", cost: 5000, lid: 1851, rid: 1851, attributes: Token.Attribute.userDictionary)
    let scorer = try AIDictionaryScorer(
      dataManager: OssDataManager.create(), userDictionary: OneWordDictionary(word))
    let reading = "ぽにょまるさんがきた"
    let path = try #require(scorer.bestPath(reading))
    #expect(path.text.hasPrefix("穂仁与丸"))
    #expect(path.properNouns.contains { $0.surface == "穂仁与丸" && $0.user })
    #expect(scorer.candidates(reading).contains { $0.text.hasPrefix("穂仁与丸") })
    #expect(scorer.cost("穂仁与丸さんが来た", reading: reading) != nil)
    // without it, nothing to propose for this name
    #expect(!self.scorer.candidates(reading).contains { $0.text.hasPrefix("穂仁与丸") })
  }

  /// The words the user committed (the prediction history) are proposed like user dictionary words, until the
  /// history is cleared.
  @Test func learnedWordsAreProposed() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "ai-history-\(UUID())")
    defer { try? FileManager.default.removeItem(at: file) }
    let storage = UserHistoryStorage(file.path)
    await storage.wait()
    var name = UserHistoryStorage.Entry()
    name.key = "ぽにょまる"
    name.value = "穂仁与丸"
    storage.insert(name)
    var kana = UserHistoryStorage.Entry()
    kana.key = "ねこ"
    kana.value = "ねこ"
    storage.insert(kana)
    let learned = AILearnedWords(storage: storage, posID: 1851)
    let scorer = try AIDictionaryScorer(dataManager: OssDataManager.create(), learnedWords: learned)
    let reading = "ぽにょまるさんがきた"
    #expect(scorer.candidates(reading).contains { $0.text.hasPrefix("穂仁与丸") })
    #expect(scorer.cost("穂仁与丸さんが来た", reading: reading) != nil)
    storage.clear()
    learned.invalidate()
    #expect(!scorer.candidates(reading).contains { $0.text.hasPrefix("穂仁与丸") })
    #expect(scorer.cost("穂仁与丸さんが来た", reading: reading) == nil)
    await storage.wait()
  }

}
