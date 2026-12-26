import Foundation
import GenmaiClient

final class Paths {
  private lazy var cheapest = find(nil)
  private var matched = [String: Path]()
  struct Edge { let end: Int, text: String, left: UInt16, right: UInt16, cost: Int }
  struct Path { var cost = 0, words = [Edge]() }
  let dictionary: AIDictionaryScorer
  let rows: [[Edge]]
  init(_ reading: String, _ dictionary: AIDictionaryScorer) {
    self.dictionary = dictionary
    rows = reading.indices.map { start in
      if Task.isCancelled { return [] }
      var edges = [Edge]()
      let i = reading.distance(from: reading.startIndex, to: start)
      dictionary.edges(String(reading[start...].prefix(40))) { length, text, l, r, cost in
        if !text.isEmpty && !text.contains("\n") && length > 0 {
          edges.append(Edge(end: i + length, text: text, left: l, right: r, cost: cost))
        }
      }
      return edges
    }
  }
  // Minimize transition and word costs, optionally restricted to one surface.
  func best(_ surface: String? = nil) -> Path? {
    guard let surface else { return cheapest }
    if let cached = matched[surface] { return cached }
    let path = find(surface)
    matched[surface] = path
    return path
  }
  private func find(_ surface: String?) -> Path? {
    let characters = surface.map(Array.init)
    var states = Array(repeating: [Int: [UInt16: Path]](), count: rows.count + 1)
    states[0][0] = [0: Path()]
    for i in rows.indices {
      if Task.isCancelled { return nil }
      for (pos, paths) in states[i] {
        let suffix = characters?.dropFirst(pos)
        let prev = paths.sorted { ($0.value.cost, $0.key) < ($1.value.cost, $1.key) }.prefix(
          surface == nil ? paths.count : 12)
        var cache = [UInt16: Path]()
        for e in rows[i] {
          if let suffix, !suffix.starts(with: e.text) { continue }
          let j = surface == nil ? 0 : pos + e.text.count
          if cache[e.left] == nil {
            for (id, path) in prev {
              let score = path.cost + dictionary.transition(id, e.left)
              if score < (cache[e.left]?.cost ?? Int.max) { cache[e.left] = Path(cost: score, words: path.words) }
            }
          }
          guard var path = cache[e.left] else { continue }
          path.cost += e.cost
          if path.cost < (states[e.end][j]?[e.right]?.cost ?? Int.max) {
            path.words.append(e)
            states[e.end][j, default: [:]][e.right] = path
          }
        }
      }
    }
    return states[rows.count][surface?.count ?? 0]?.map { rid, path in
      Path(cost: path.cost + dictionary.transition(rid, 0), words: path.words)
    }.min { $0.cost < $1.cost }
  }
  func hint() -> String {
    var result = ""
    var seen = Set<String>()
    for e in best()?.words ?? []
    where (1920...1929).contains(e.left) && e.text.count >= 2 && e.text.contains(/[一-鿿々ァ-ヶ]/)
      && seen.insert(e.text).inserted
    {
      let added = (result.isEmpty ? "" : "\u{ee09}") + e.text
      if result.count + added.count > 64 { break }
      result += added
    }
    return result.isEmpty ? "" : "\u{ee08}" + result
  }
  func lattice(_ encode: (Character) -> [Int32]) -> Lattice {
    var children = Array(repeating: [Int32: Int](), count: rows.count + 1)
    var ends = Array(repeating: [Int](), count: rows.count + 1)
    for (i, row) in rows.enumerated() {
      for e in row {
        var node = i
        for c in e.text {
          for id in encode(c) {
            if children[node][id] == nil {
              children[node][id] = children.count
              children.append([:])
              ends.append([])
            }
            node = children[node][id] ?? i
          }
        }
        if node != i && !ends[node].contains(e.end) { ends[node].append(e.end) }
      }
    }
    return Lattice(children: children, endings: ends, final: rows.count)
  }
}
