// Genmai v2 model installation, conversion and offline diagnostics.
import Foundation
import GenmaiAI
import GenmaiAIClient
import GenmaiBase
import GenmaiClient
import GenmaiCore
import Synchronization

func fail(_ msg: String) -> Never {
  FileHandle.standardError.write(Data((msg + "\n").utf8))
  exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
  fail(
    "usage: genmai-cli install|convert|eval|compare|segment-eval|session-eval ... (see Sources/genmai-cli/main.swift)"
  )
}
args.removeFirst()

@MainActor func option(_ name: String) -> String? {
  guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
  let v = args[i + 1]
  args.removeSubrange(i...(i + 1))
  return v
}

@MainActor func flag(_ name: String) -> Bool {
  guard let i = args.firstIndex(of: name) else { return false }
  args.remove(at: i)
  return true
}

@MainActor func modelDirectory() -> URL {
  if let m = option("--model") { return URL(filePath: m) }
  if let e = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] { return URL(filePath: e) }
  return AIConversionSettings.load().resolvedModelDirectory
}

@MainActor func loadConverter() async -> GenmaiConverter {
  let dir = modelDirectory()
  do {
    let scorer = try AIDictionaryScorer(
      dataManager: OssDataManager.create(path: option("--data") ?? OssDataManager.defaultDataPath))
    let c = try GenmaiConverter(directory: dir, dictionary: GenmaiDictionary(scorer))
    print(
      String(format: "model %@: load %.2f s, footprint %.1f MB", dir.path, c.loadSeconds, physicalFootprintMB().current)
    )
    return c
  } catch {
    fail("cannot load \(dir.path): \(error)")
  }
}

struct EvalItem {
  var query: String
  var answers: [String]
  var context: String
  var id: String
}

/// A JSON string or number as text (the item ids of the evaluation sets are either).
struct JSONScalarText: Decodable, CustomStringConvertible {
  var description: String

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let string = try? container.decode(String.self) {
      description = string
    } else if let int = try? container.decode(Int.self) {
      description = String(int)
    } else {
      description = String(try container.decode(Double.self))
    }
  }
}

/// A line of an AJIMEE-style .jsonl set.
private struct JSONLItem: Decodable {
  var reading: String
  var positives: [String]
  var leftContext: String?
  var id: JSONScalarText

  enum CodingKeys: String, CodingKey {
    case reading, positives, id
    case leftContext = "left_context"
  }
}

/// An item of a .json set.
private struct JSONItem: Decodable {
  var query: String
  var answer: [String]
  var leftContext: String?

  enum CodingKeys: String, CodingKey {
    case query, answer
    case leftContext = "left_context"
  }
}

func loadSet(_ path: String) throws -> [EvalItem] {
  let data = try Data(contentsOf: URL(filePath: path))
  let decoder = JSONDecoder()
  if path.hasSuffix(".jsonl") {
    return try String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
      let r = try decoder.decode(JSONLItem.self, from: Data(line.utf8))
      return EvalItem(query: r.reading, answers: r.positives, context: r.leftContext ?? "", id: r.id.description)
    }
  }
  return try decoder.decode([JSONItem].self, from: data).map { x in
    EvalItem(query: x.query, answers: x.answer, context: x.leftContext ?? "", id: x.query)
  }
}

/// The result file of `eval` (and of the Python reference): per item its n-best list.
struct EvalResultFile: Decodable {
  struct Output: Decodable {
    var text: String
    var score: Double
  }

  struct Item: Decodable {
    var id: JSONScalarText
    var query: String
    var outputs: [Output]?
  }

  var items: [Item]
}

func percentile(_ xs: [Double], _ p: Double) -> Double {
  let s = xs.sorted()
  return s[min(s.count - 1, Int(Double(s.count) * p))]
}

func median(_ xs: [Double]) -> Double {
  let s = xs.sorted()
  let n = s.count
  return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}

func prefix(_ s: String, _ n: Int) -> String {
  String(String.UnicodeScalarView(s.unicodeScalars.prefix(n)))
}

switch command {
case "install":
  let tag = option("--tag")
  guard option("--size") == nil else { fail("The model is selected automatically. Omit --size.") }
  let size = AIModelSize.default
  let release: GenmaiModelRelease
  do {
    if let tag {
      release = try await GenmaiModelRelease.fetch(repository: size.repository, tag: tag)
    } else {
      release = try await GenmaiModelRelease.latest(repository: size.repository)
    }
  } catch {
    fail("cannot look up the model release: \(error)")
  }
  let dst = args.first.map { URL(filePath: $0) } ?? AIConversionSettings.defaultModelDirectory(for: size)
  print(
    "installing Genmai \(release.info.version)"
      + " into \(dst.path)")
  let last = Mutex<String>("")
  do {
    let t = Date()
    try await AIModelInstaller.install(release, to: dst) { phase in
      let line: String
      switch phase {
      case .downloading(let received, let total):
        line = String(format: "downloading %.0f%%", Double(received) / Double(max(total, 1)) * 100)
      case .verifying:
        line = "verifying"
      case .installing:
        line = "installing"
      case .preparing:
        line = "preparing the Core ML model"
      }
      let changed = last.withLock { l in
        defer { l = line }
        return l != line
      }
      if changed { print(line) }
    }
    print(String(format: "installed in %.1f s", Date().timeIntervalSince(t)))
  } catch {
    fail("install failed: \(error)")
  }

case "convert":
  let ctx = option("--context") ?? ""
  guard let count = Int(option("--count") ?? "5"), (1...32).contains(count) else { fail("--count must be 1...32") }
  let c = await loadConverter()
  for reading in args {
    let t = Date()
    let r = try await c.convert(reading, context: ctx).prefix(count)
    print(String(format: "%@  (%.0f ms)", reading, Date().timeIntervalSince(t) * 1000))
    for x in r { print(String(format: "  %8.3f  %@", x.score, x.text)) }
  }

case "eval":
  guard let tag = option("--tag") else { fail("eval needs --tag") }
  guard let count = Int(option("--count") ?? "5"), (1...32).contains(count) else { fail("--count must be 1...32") }
  let outDir = URL(filePath: option("--out-dir") ?? ".")
  let everyKey = flag("--every-key")
  let c = await loadConverter()
  for path in args {
    let name = String(URL(filePath: path).lastPathComponent.split(separator: ".")[0])
    let items: [EvalItem]
    do { items = try loadSet(path) } catch { fail("cannot read \(path): \(error)") }
    var out: [[String: Any]] = []
    var ts: [Double] = []
    var bg: [Double] = []
    var hits = 0
    for x in items {
      let hyps: [GenmaiCandidate]
      let t: Date
      if everyKey {
        // the IME's speculation: the whole composition is converted after every keystroke
        let n = x.query.unicodeScalars.count
        for i in 1..<max(n, 1) {
          let t0 = Date()
          _ = try await c.convert(prefix(x.query, i), context: x.context)
          bg.append(Date().timeIntervalSince(t0) * 1000)
        }
      }
      t = Date()
      hyps = Array(try await c.convert(x.query, context: x.context).prefix(count))
      ts.append(Date().timeIntervalSince(t) * 1000)
      if let top = hyps.first, x.answers.contains(top.text) { hits += 1 }
      out.append([
        "query": x.query, "answers": x.answers, "id": x.id, "latency_ms": ts.last ?? 0,
        "outputs": hyps.map { ["text": $0.text, "score": $0.score] as [String: Any] },
      ])
    }
    let json: [String: Any] = ["n_best": count, "execution_time": ts.reduce(0, +) / 1000, "items": out]
    let file = outDir.appending(path: "gen_\(tag)_c19_\(name).json")
    try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: file)
    print(
      String(
        format: "%@: top1 (exact) %.1f%%  latency median %.0f ms p90 %.0f ms max %.0f ms  (n=%d)",
        name, Double(hits) / Double(items.count) * 100, median(ts), percentile(ts, 0.9), ts.max() ?? 0,
        items.count))
    if !bg.isEmpty {
      print(
        String(
          format: "  background %@ while typing: %d (median %.1f ms, mean %.1f, max %.0f ms)",
          "conversions", bg.count, median(bg),
          bg.reduce(0, +) / Double(bg.count), bg.max() ?? 0))
    }
    let fp = physicalFootprintMB()
    print(String(format: "  footprint %.1f MB (peak %.1f MB)", fp.current, fp.peak))
  }

case "compare":
  guard args.count == 2 else { fail("usage: genmai-cli compare <ours.json> <reference.json>") }
  func items(_ p: String) throws -> [String: [EvalResultFile.Output]] {
    let j = try JSONDecoder().decode(EvalResultFile.self, from: Data(contentsOf: URL(filePath: p)))
    var d: [String: [EvalResultFile.Output]] = [:]
    for x in j.items { d["\(x.id)\u{0}\(x.query)"] = x.outputs }
    return d
  }
  let a = try items(args[0])
  let b = try items(args[1])
  var n = 0
  var top1 = 0
  var all = 0
  var sameSet = 0
  var maxDiff = 0.0
  var diffs: [String] = []
  for (k, ob) in b.sorted(by: { $0.key < $1.key }) {
    guard let oa = a[k] else { continue }
    n += 1
    let ta = oa.map(\.text)
    let tb = ob.map(\.text)
    if ta.first == tb.first { top1 += 1 } else { diffs.append(k) }
    if ta == tb {
      all += 1
      for (x, y) in zip(oa, ob) {
        maxDiff = max(maxDiff, abs(x.score - y.score))
      }
    }
    if Set(ta) == Set(tb) { sameSet += 1 }
  }
  print(
    String(
      format:
        "items %d: top-1 identical %d (%.1f%%), n-best identical %d (%.1f%%), same n-best set %d; max |score diff| on identical lists %.4f",
      n, top1, Double(top1) / Double(max(n, 1)) * 100, all, Double(all) / Double(max(n, 1)) * 100, sameSet, maxDiff))
  for k in diffs.prefix(20) {
    let q = k.split(separator: "\u{0}").last.map(String.init) ?? k
    let fa = (a[k] ?? []).prefix(2).map { "\($0.text) \(String(format: "%.3f", $0.score))" }
    let fb = (b[k] ?? []).prefix(2).map { "\($0.text) \(String(format: "%.3f", $0.score))" }
    print("  \(q)\n    swift:  \(fa)\n    python: \(fb)")
  }

case "segment-eval":
  try await runSegmentEval()

case "session-eval":
  await runSessionEval(args)

default:
  fail("unknown command \(command)")
}
