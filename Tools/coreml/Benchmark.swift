import Foundation
import GenmaiAI
import GenmaiClient
import Synchronization

private func footprint() -> Double {
  var info = rusage_info_v0()
  let rc = withUnsafeMutablePointer(to: &info) { ptr in
    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0) }
  }
  return rc == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : 0
}

func benchmark(_ root: URL, _ data: String, _ input: URL, _ output: URL) throws {
  struct Question: Decodable {
    let id, input, contextText, query, leftContext: String?
    let answer: [String]?
  }
  struct Key: Decodable { let id: String, acceptedOutputs: [String] }
  let hard = input.pathExtension == "jsonl"
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  func lines<T: Decodable>(_ type: T.Type, _ url: URL) throws -> [T] {
    try Data(contentsOf: url).split(separator: 10).map { try decoder.decode(type, from: $0) }
  }
  let questions =
    hard ? try lines(Question.self, input) : try decoder.decode([Question].self, from: Data(contentsOf: input))
  var keys = [String: [String]]()
  if hard {
    for k in try lines(Key.self, input.deletingLastPathComponent().appending(path: "answer_key.jsonl")) {
      keys[k.id] = k.acceptedOutputs
    }
  }
  guard !questions.isEmpty else { throw ModelFileError("Empty benchmark") }
  let baseline = footprint()
  let model = try Hybrid(root, data: data)
  try model.decoder.prepare()
  func predict(_ q: Question) throws -> String {
    guard let r = q.input ?? q.query else { throw ModelFileError("Missing reading") }
    return try autoreleasepool { try model.convert(r, q.contextText ?? q.leftContext ?? "") }
  }
  for q in questions.prefix(4) { _ = try predict(q) }
  try Data().write(to: output, options: .withoutOverwriting)
  let file = try FileHandle(forWritingTo: output)
  defer { try? file.close() }
  let peak = Mutex<Double>(footprint())
  let timer = DispatchSource.makeTimerSource()
  timer.schedule(deadline: .now(), repeating: .milliseconds(10))
  timer.setEventHandler {
    let value = footprint()
    peak.withLock { $0 = max($0, value) }
  }
  timer.resume()
  defer { timer.cancel() }
  var hits = 0
  var times = [Double]()
  for (i, q) in questions.enumerated() {
    let start = ProcessInfo.processInfo.systemUptime
    let text = try predict(q)
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    times.append(ms)
    guard let answers = q.answer ?? keys[q.id ?? ""] else { throw ModelFileError("Missing answer") }
    if answers.contains(text) { hits += 1 }
    let id: Any = if let id = q.id { id } else { i }
    let row: [String: Any] = ["id": id, "prediction": text, "ms": ms, "mib": footprint()]
    try file.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: .sortedKeys) + Data([10]))
  }
  times.sort()
  print(
    "\(hits)/\(questions.count)",
    String(
      format: "mean %.2f ms, median %.2f ms, p95 %.2f ms, baseline %.1f MiB, peak %.1f MiB",
      times.reduce(0, +) / Double(times.count), times[times.count / 2], times[(times.count - 1) * 95 / 100], baseline,
      peak.withLock { $0 }))
}
