// Experimental CLI only. Search a graph of alternative conversion boundaries.
import Foundation
import GenmaiAI
import GenmaiAIClient
import GenmaiBase
import GenmaiClient
import GenmaiCore

private struct ReadingGraph {
  struct Arc {
    var end: Int
    var dictionary: [String] = []
    var generated: [String] = []
  }

  var arcs: [[Arc]]
  var suffix: [String?]
  var splits = Set<[Int]>()

  mutating func add(_ start: Int, _ end: Int, _ values: [String], generated: Bool = false) {
    guard end > start, !values.isEmpty else { return }
    if !arcs[start].contains(where: { $0.end == end }) { arcs[start].append(Arc(end: end)) }
    guard let i = arcs[start].firstIndex(where: { $0.end == end }) else { return }
    if generated {
      for value in values where !arcs[start][i].generated.contains(value) {
        arcs[start][i].generated.append(value)
      }
    } else if arcs[start][i].dictionary.isEmpty {
      arcs[start][i].dictionary = values
    }
  }

  mutating func include(_ segments: Segments, reading: String) {
    let parts = segments.conversionSegments
    guard parts.map(\.key).joined() == reading, parts.allSatisfy({ !$0.candidates.isEmpty && $0.keyLen > 0 }),
      splits.insert(parts.map(\.keyLen)).inserted
    else { return }
    var pos = 0
    for part in parts {
      var seen = Set<String>()
      let values = part.candidates.map(\.value).filter { !$0.isEmpty && seen.insert($0).inserted }
      add(pos, pos + part.keyLen, values)
      pos += part.keyLen
    }
  }

  init(reading: String, converter: any ConverterInterface, generated: [String]) {
    let size = reading.unicodeScalars.count
    arcs = Array(repeating: [], count: size + 1)
    suffix = Array(repeating: nil, count: size + 1)
    suffix[size] = ""
    let request = ConversionRequestBuilder().setKey(reading).build()
    let base = Segments()
    guard converter.startConversion(request, base) else { fail("Dictionary conversion failed") }
    include(base, reading: reading)
    guard !splits.isEmpty else { fail("Incomplete dictionary conversion") }
    let parts = base.conversionSegments
    // Merge adjacent segments and split the longest segment at alternate boundaries.
    func resized(_ index: Int, _ lengths: [Int]) -> Segments? {
      guard lengths.allSatisfy({ (1...255).contains($0) }) else { return nil }
      let copy = base.copy()
      return converter.resizeSegments(copy, request, index, lengths.map { UInt8($0) }) ? copy : nil
    }
    for i in parts.indices.dropLast() {
      if let other = resized(i, [parts[i].keyLen + parts[i + 1].keyLen]) {
        include(other, reading: reading)
      }
    }
    if let i = parts.indices.max(by: { parts[$0].keyLen < parts[$1].keyLen }) {
      let length = parts[i].keyLen
      for cut in [length / 2, length - 1] where cut > 0 {
        if let other = resized(i, [cut, length - cut]) { include(other, reading: reading) }
      }
    }
    let keys = parts.map(\.key)
    let candidates = parts.map { $0.candidates.map(\.value) }
    var offsets = [0]
    for (index, part) in parts.enumerated() { offsets.append(offsets[index] + part.keyLen) }
    for text in generated {
      guard let groups = AIConversionAligner.plan(surface: text, segmentKeys: keys, candidates: candidates) else {
        continue
      }
      for group in groups {
        add(offsets[group.segments.lowerBound], offsets[group.segments.upperBound], [group.text], generated: true)
      }
    }
    for start in (0..<size).reversed() {
      for arc in arcs[start] {
        guard let tail = suffix[arc.end], let value = arc.generated.first ?? arc.dictionary.first else { continue }
        suffix[start] = value + tail
        break
      }
    }
  }
}

private struct Path {
  var text: String
  var ends: [Int]
}

/// The cache is local to one reading and one left context. All paths ending at
/// the same offset use the same provisional suffix, including the final EOS.
@MainActor private final class BeamScorer {
  let model: GenmaiConverter
  let reading: String
  let context: String
  let capacity: Int
  let prompt: Int
  var maximum = 0
  var cache = [String: Double]()

  init(_ model: GenmaiConverter, _ item: EvalItem, _ capacity: Int) {
    self.model = model
    reading = item.query
    context = item.context
    self.capacity = capacity
    prompt = GenmaiPrompt.ids(model.tokenizer, reading: reading, context: context).count
  }

  func score(_ texts: [String]) async throws {
    var seen = Set<String>()
    let missing = texts.filter { cache[$0] == nil && seen.insert($0).inserted }
    guard !missing.isEmpty else { return }
    for text in missing {
      maximum = max(maximum, prompt + model.tokenizer.encode(text).count + 1)
    }
    guard maximum <= capacity, context.unicodeScalars.count <= GenmaiPrompt.maxContextLength else {
      fail("Full input needs \(maximum) slots (capacity \(capacity))")
    }
    let scores = try await model.score(missing, reading: reading, context: context)
    for (text, value) in zip(missing, scores) {
      guard let value, value.isFinite else { fail("Invalid full-input score") }
      cache[text] = value
    }
  }

  private func cachedScore(_ text: String) -> Double {
    guard let value = cache[text] else { fail("Missing full-input score") }
    return value
  }

  func search(
    _ graph: ReadingGraph, generated: [String], width: Int, top: Int,
    advice: AIDictionaryAdvice
  ) async throws -> [String: Any] {
    var paths = Array(repeating: [Path](), count: graph.arcs.count)
    paths[0] = [Path(text: "", ends: [])]
    let last = paths.count - 1
    // Whole generated sequences always compete, even when alignment fails.
    paths[last] = generated.map { Path(text: $0, ends: [last]) }
    for pos in paths.indices where !paths[pos].isEmpty {
      guard let suffix = graph.suffix[pos] else { continue }
      var seen = Set<String>()
      let distinct = paths[pos].filter { seen.insert($0.text).inserted }
      try await score(distinct.map { $0.text + suffix })
      let ranked = distinct.sorted { cachedScore($0.text + suffix) > cachedScore($1.text + suffix) }
      paths[pos] = Array(ranked.prefix(width))
      for arc in graph.arcs[pos] {
        let choices = arc.dictionary.prefix(top) + arc.generated
        for path in paths[pos] {
          for word in choices {
            paths[arc.end].append(Path(text: path.text + word, ends: path.ends + [arc.end]))
          }
        }
      }
    }
    let finalists = paths[last]
    let pool = finalists.map { GenmaiCandidate(text: $0.text, score: cachedScore($0.text)) }
    let ranked = try await model.rerank(pool, context: context, includeProposals: true)
    let ordered = advice.rerank(ranked.map(\.text), ranked.map(\.score), reading, [])
    var output = try await model.rankInContext(ordered, reading: reading, context: context)
    if let top = output.first, let preferred = advice.preferredSpelling(reading, top, context),
      output.contains(preferred)
    {
      output = [preferred] + output.filter { $0 != preferred }
    }
    guard let winner = output.first, let path = finalists.first(where: { $0.text == winner }) else {
      fail("No surviving beam")
    }
    // Diagnostic only: retain the incumbent outside the width budget when
    // the existing dictionary rule independently recommends it.
    var restored = winner
    if let incumbent = generated.first, !output.contains(incumbent),
      advice.preferredSpelling(reading, winner, context) == incumbent
    {
      restored = incumbent
    }
    return ["text": winner, "ends": path.ends, "pool": output, "raw": finalists[0].text, "restored": restored]
  }
}

@MainActor
func runMixedBeam(
  _ path: String, data: String, generator: GenmaiConverter, scorer: AIDictionaryScorer,
  options: GenmaiOptions, advice: AIDictionaryAdvice, settings: String
) async throws {
  let configurations = settings.split(separator: ",").map { pair -> (Int, Int) in
    let fields = pair.split(separator: "x")
    guard fields.count == 2, let top = Int(fields[0]), let width = Int(fields[1]),
      (1...100).contains(top), (1...30).contains(width)
    else { fail("Expected --mixed-beam 5x5,10x10") }
    return (top, width)
  }
  guard !configurations.isEmpty else { fail("Specify at least one beam configuration") }
  let profile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: profile) }
  SystemUtil.setUserProfileDirectory(profile.path)
  let engine = try Engine.createEngine(OssDataManager.create(path: data))
  let capacity = await generator.promptCapacity
  for (i, item) in try loadSet(path).enumerated() {
    await generator.setDictionary(
      properNouns: { scorer.bestPath($0)?.properNouns.map(\.surface) ?? [] },
      lattice: { scorer.lattice($0) }, draft: { scorer.bestPath($0)?.text })
    let raw = try await generator.convert(item.query, context: item.context, options: options)
    let generated = try await GenmaiAugmenter.advise(
      raw, reading: item.query, context: item.context,
      chunk: options.chunk, advice: advice, converter: generator)
    await generator.setDictionary(properNouns: nil, lattice: nil)
    let graph = ReadingGraph(reading: item.query, converter: engine.getConverter(), generated: generated)
    let beam = BeamScorer(generator, item, capacity)
    var row: [String: Any] = [
      "index": i, "generated": generated, "splits": graph.splits.sorted { $0.lexicographicallyPrecedes($1) },
    ]
    for (top, width) in configurations {
      row["\(top)x\(width)"] = try await beam.search(
        graph, generated: generated, width: width, top: top, advice: advice)
    }
    row["slots"] = beam.maximum
    row["scored"] = beam.cache.count
    let data = try JSONSerialization.data(withJSONObject: row)
    try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
  }
}
