// Offline experiment: freeze the engine's boundaries and rank only its candidates.
import Foundation
import GenmaiAI
import GenmaiBase
import GenmaiCore

@MainActor
func runSegmentEval() async throws {
  let path = option("--data") ?? OssDataManager.defaultDataPath
  let left = option("--left")
  guard let n = Int(option("--top") ?? "10"), (1...200).contains(n),
    let window = Int(left ?? "500"), (0...500).contains(window)
  else { fail("Expected --top 1...200 and --left 0...500") }
  let contextual = flag("--contextual")
  let profile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: profile) }
  SystemUtil.setUserProfileDirectory(profile.path)
  let engine = try Engine.createEngine(OssDataManager.create(path: path))
  let model = await loadConverter()
  guard args.count == 1 else { fail("segment-eval requires one evaluation set") }
  let capacity = await model.promptCapacity
  var maximum = 0
  let items = try loadSet(args[0])
  var correct = 0
  var available = 0
  var plain = 0
  var count = 0
  for (i, item) in items.enumerated() {
    let segments = Segments()
    let request = ConversionRequestBuilder().setKey(item.query).build()
    guard engine.getConverter().startConversion(request, segments),
      segments.conversionSegments.map(\.key).joined() == item.query
    else { fail("Cannot segment item \(i)") }
    var text = ""
    var original = ""
    var pools = [[String]]()
    var keys = [String]()
    var choices = [Int]()
    let parts = segments.conversionSegments
    let defaults = parts.map { $0.candidates.first?.value ?? "" }
    for (j, segment) in parts.enumerated() {
      var seen = Set<String>()
      let pool = Array(segment.candidates.map(\.value).filter { seen.insert($0).inserted }.prefix(n))
      guard let first = pool.first else { fail("Empty segment at item \(i)") }
      // Default: condition on the entire reading, including all later segments.
      // Hold the other spellings fixed at the selected prefix and dictionary suffix.
      let context = left == nil ? item.context : String((item.context + text).suffix(window))
      let reading = left == nil ? item.query : segment.key
      let suffix = defaults.dropFirst(j + 1).joined()
      let outputs = left == nil ? pool.map { text + $0 + suffix } : pool
      let prompt = GenmaiPrompt.ids(model.tokenizer, reading: reading, context: context).count
      let needed = prompt + (outputs.map { model.tokenizer.encode($0).count }.max() ?? 0) + 1
      maximum = max(maximum, needed)
      guard needed <= capacity, context.unicodeScalars.count <= GenmaiPrompt.maxContextLength else {
        fail("Full context exceeds model capacity at item \(i), segment \(j): \(needed) slots")
      }
      let scores = try await model.score(outputs, reading: reading, context: context)
      guard scores.allSatisfy({ $0?.isFinite == true }) else { fail("Unscored candidate at item \(i)") }
      var ranked = zip(outputs, scores).compactMap { value, score in
        score.map { GenmaiCandidate(text: value, score: $0) }
      }.sorted { $0.score > $1.score }
      if contextual {
        ranked = try await model.rerank(ranked, context: context, includeProposals: true)
      }
      var order = ranked.map(\.text)
      if contextual {
        order = try await model.rankInContext(order, reading: reading, context: context)
      }
      guard let best = order.first, let choice = outputs.firstIndex(of: best) else { fail("No winner") }
      let winner = pool[choice]
      original += first
      text += winner
      pools.append(pool)
      keys.append(segment.key)
      choices.append(choice)
      count += 1
    }
    if item.answers.contains(text) { correct += 1 }
    if item.answers.contains(original) { plain += 1 }
    // Only the diagnostic upper bound sees answers. Never feed them into the context.
    var tails = Set(item.answers)
    for pool in pools {
      var next = Set<String>()
      for tail in tails {
        for value in pool where tail.hasPrefix(value) { next.insert(String(tail.dropFirst(value.count))) }
      }
      tails = next
    }
    if tails.contains("") { available += 1 }
    let row: [String: Any] = [
      "index": i, "text": text, "original": original, "keys": keys,
      "choices": choices, "pools": pools, "reachable": tails.contains(""),
    ]
    print(String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self))
  }
  print(
    "N=\(n) left=\(left ?? "full") slots=\(maximum)/\(capacity) contextual=\(contextual) segments=\(count) items=\(items.count) plain=\(plain) ranked=\(correct) reachable=\(available)"
  )
}
