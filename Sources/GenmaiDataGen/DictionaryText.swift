// Not in Mozc: the dictionaries of a data set as text and back (genmai-datagen dump-dictionary / build-dictionary).
// The source text of a data set built elsewhere (Data/genmai_optimized.data) is not kept; this recovers it, with
// the costs the engine uses (the system dictionary codec stores some costs without their low 8 bits), and builds a
// data set from an edited text. A dump rebuilt on its base is byte-identical to the base.

import Foundation
import GenmaiBase
import GenmaiCore

public enum DictionaryText {
  /// The dictionaries of a data set in Mozc's dictionary format: one entry per line, tab separated: reading, lid,
  /// rid, cost, surface and, for spelling corrections, the label SPELLING_CORRECTION.
  public struct Dump: Sendable {
    public var dictionary = ""
    public var dictionaryEntries = 0
    public var suffixDictionary = ""
    public var suffixDictionaryEntries = 0
  }

  /// The magic number of a data set image (the OSS or the testing one).
  public static func magic(of image: some Collection<UInt8>) throws -> [UInt8] {
    guard let magic = [DataGenSources.ossMagic, DataGenSources.mockMagic].first(where: { image.starts(with: $0) })
    else { throw DataGenError.invalidInput("not a data set") }
    return magic
  }

  static func line(_ token: Token) -> String {
    let label = token.attributes & Token.Attribute.spellingCorrection != 0 ? "\tSPELLING_CORRECTION" : ""
    return "\(token.key)\t\(token.lid)\t\(token.rid)\t\(token.cost)\t\(token.value)\(label)\n"
  }

  /// The system dictionary (key by key in key id order) and the suffix dictionary of `dataManager`.
  public static func dump(_ dataManager: DataManager) throws -> Dump {
    var dump = Dump()
    try SystemDictionary.Builder(image: dataManager.getSystemDictionaryData()).build().forEachToken {
      dump.dictionary += line($0)
      dump.dictionaryEntries += 1
    }

    final class Collector: DictionaryCallback {
      var tokens: [Token] = []
      func onToken(_ key: String, _ expandedKey: String, _ token: Token) -> DictionaryCallbackResult {
        tokens.append(token)
        return .traverseContinue
      }
    }
    let data = dataManager.getSuffixDictionaryData()
    let collector = Collector()
    // every key has the empty prefix
    SuffixDictionary(data.keyArray, data.valueArray, data.tokenArray).lookupPredictive("", callback: collector)
    dump.suffixDictionary = collector.tokens.map(line).joined()
    dump.suffixDictionaryEntries = collector.tokens.count
    return dump
  }

  /// The connection matrix as connection_single_column.txt: the number of ids, then the transition cost of every
  /// rid, lid pair, rid-major.
  public static func connection(_ dataManager: DataManager) throws -> String {
    let connector = try Connector.create(dataManager.getConnectorData())
    let n = connector.size
    var text = "\(n)\n"
    for rid in 0..<n {
      for lid in 0..<n {
        text += "\(connector.getTransitionCost(UInt16(rid), UInt16(lid)))\n"
      }
    }
    return text
  }

  /// The data set `base` with its system dictionary rebuilt from the dictionary text files `dictionaryFiles`
  /// (joined by ",") and, if given, its suffix dictionary from `suffixFile`. Every other section is `base`'s, so
  /// the texts must use its ids.
  public static func rebuild(base: [UInt8], dictionaryFiles: String, suffixFile: String? = nil) throws
    -> (image: [UInt8], dictionaryEntries: Int)
  {
    let magic = try magic(of: base)
    let posMatcher = PosMatcher(
      try DataManager.createFromArray(DataView(copying: base), magic: magic).getPosMatcherData())
    let loader = TextDictionaryLoader(posMatcher)
    loader.load(dictionaryFiles, "")  // spelling corrections are entries with the SPELLING_CORRECTION label
    guard !loader.tokens.isEmpty else { throw DataGenError.invalidInput("no entries in \(dictionaryFiles)") }
    let builder = SystemDictionaryBuilder()
    builder.buildFromTokens(loader.tokens)
    var replaced = ["dict": builder.writeToBytes()]
    if let suffixFile {
      let (key, value, token) = try GenSuffixData.generate(suffixFile)
      replaced["suffix_key"] = key
      replaced["suffix_value"] = value
      replaced["suffix_token"] = token
    }

    // The metadata has no alignments: genmai-datagen aligns every section at 32 bits (GenmaiDataSet.entries); a
    // base written with 64 has all its offsets at multiples of 8 bytes.
    let sections = try DataSetDiff.sections(base)
    let alignment = sections.allSatisfy { $0.offset % 8 == 0 } ? 64 : 32
    var writer = DataSetWriter(magic: magic)
    for section in sections {
      writer.add(
        section.name, alignment, replaced[section.name] ?? Array(base[section.offset..<(section.offset + section.size)])
      )
    }
    return (writer.finish(), loader.tokens.count)
  }
}
