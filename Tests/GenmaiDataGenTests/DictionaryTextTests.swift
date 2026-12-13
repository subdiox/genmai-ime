// Tests of DictionaryText (genmai-datagen dump-dictionary / build-dictionary; not in Mozc) on the testing data set.

import Foundation
import GenmaiBase
import GenmaiCore
import GenmaiDataGen
import Testing

@Suite(
  .enabled(
    if: FileManager.default.fileExists(atPath: DataGenTestPaths.mockData),
    "Data/mock_genmai.data is missing (run Tools/build_data.sh)"))
struct DictionaryTextTests {
  let base: [UInt8]
  let dump: DictionaryText.Dump
  let directory: String

  init() throws {
    base = try FileUtil.getContentBytes(DataGenTestPaths.mockData)
    dump = try DictionaryText.dump(
      DataManager.createFromArray(DataView(copying: base), magic: DictionaryText.magic(of: base)))
    directory = (NSTemporaryDirectory() as NSString).appendingPathComponent("genmai-dictionary-text-\(UUID())")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
  }

  func write(_ name: String, _ text: String) throws -> String {
    let path = (directory as NSString).appendingPathComponent(name)
    try FileUtil.setContents(path, Array(text.utf8))
    return path
  }

  @Test func dumpHasTheSourceEntries() throws {
    let lines = Set(dump.dictionary.split(separator: "\n"))
    #expect(dump.dictionaryEntries > 60000)
    #expect(dump.dictionaryEntries == dump.dictionary.utf8.count(where: { $0 == UInt8(ascii: "\n") }))
    // an entry of data/test/dictionary/dictionary.txt whose cost the codec stores exactly
    let source = try String(
      contentsOfFile: DataGenTestPaths.srcRoot + "/data/test/dictionary/dictionary.txt", encoding: .utf8)
    let found = source.split(separator: "\n").prefix(2000).count(where: { lines.contains($0) })
    #expect(found > 1000)
    #expect(dump.suffixDictionaryEntries > 0)
  }

  @Test func rebuiltDumpIsTheBase() throws {
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let rebuilt = try DictionaryText.rebuild(
      base: base, dictionaryFiles: try write("dictionary.txt", dump.dictionary),
      suffixFile: try write("suffix_dictionary.txt", dump.suffixDictionary))
    #expect(rebuilt.dictionaryEntries == dump.dictionaryEntries)
    #expect(DataSetDiff.report(actual: rebuilt.image, expected: base) == nil)
  }

  @Test func addedEntryIsInTheRebuiltDictionary() throws {
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let noun = try #require(dump.dictionary.split(separator: "\n").first { $0.hasSuffix("\t東京") })
    let ids = noun.split(separator: "\t")[1...2].joined(separator: "\t")
    let entry = "げんまいてすとご\t\(ids)\t3000\t玄米試験語\n"
    let rebuilt = try DictionaryText.rebuild(
      base: base, dictionaryFiles: try write("dictionary.txt", dump.dictionary + entry))
    #expect(rebuilt.dictionaryEntries == dump.dictionaryEntries + 1)
    let again = try DictionaryText.dump(
      DataManager.createFromArray(DataView(copying: rebuilt.image), magic: DictionaryText.magic(of: rebuilt.image)))
    // the codec may store the cost without its low 8 bits
    let added = again.dictionary.split(separator: "\n").filter { $0.hasPrefix("げんまいてすとご\t") }
    #expect(added.count == 1)
    #expect(added.first?.hasPrefix("げんまいてすとご\t\(ids)\t") == true)
    #expect(added.first?.hasSuffix("\t玄米試験語") == true)
    #expect(again.suffixDictionary == dump.suffixDictionary)
  }
}
