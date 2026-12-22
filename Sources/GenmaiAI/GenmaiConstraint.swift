// Intersect the output vocabulary with the dictionary lattice one token at a time.
// Both operate on bytes: a BPE token may split a scalar or span several words.
struct GenmaiTokenTrie {
  struct Node {
    var children: [UInt8: Int] = [:]
    var ids: [Int] = []
  }
  var nodes = [Node()]

  mutating func insert(_ bytes: [UInt8], id: Int) {
    guard !bytes.isEmpty else { return }
    var node = 0
    for byte in bytes {
      if let next = nodes[node].children[byte] {
        node = next
      } else {
        let next = nodes.count
        nodes[node].children[byte] = next
        nodes.append(Node())
        node = next
      }
    }
    nodes[node].ids.append(id)
  }
}

struct GenmaiConstraint {
  // Nodes 0...end are reading boundaries. Other nodes are prefixes of spellings
  // starting at one boundary. A spelling can end at several different boundaries.
  private struct Node {
    var children: [UInt8: Int] = [:]
    var endings: Set<Int> = []
  }
  typealias State = Set<Int>
  private var nodes: [Node]
  let end: Int

  init(_ lattice: [[(end: Int, text: String)]]) {
    end = lattice.count
    nodes = Array(repeating: Node(), count: end + 1)
    for (start, edges) in lattice.enumerated() {
      for edge in edges where edge.end > start && edge.end <= end && !edge.text.isEmpty {
        var node = start
        for byte in edge.text.utf8 {
          if let next = nodes[node].children[byte] {
            node = next
          } else {
            let next = nodes.count
            nodes[node].children[byte] = next
            nodes.append(Node())
            node = next
          }
        }
        nodes[node].endings.insert(edge.end)
      }
    }
  }

  /// Token id → all positions still reachable after emitting that token.
  func transitions(from state: State, vocabulary: GenmaiTokenTrie, eos: Int) -> [Int: State] {
    var result: [Int: State] = [:]
    if state.contains(end) { result[eos] = [end] }
    func visit(_ node: Int, _ token: Int) {
      for (byte, child) in nodes[node].children {
        guard let next = vocabulary.nodes[token].children[byte] else { continue }
        let prefix = nodes[child]
        let entry = vocabulary.nodes[next]
        for id in entry.ids {
          if !prefix.children.isEmpty { result[id, default: []].insert(child) }
          result[id, default: []].formUnion(prefix.endings)
        }
        if !entry.children.isEmpty {
          visit(child, next)
          for boundary in prefix.endings { visit(boundary, next) }
        }
      }
    }
    for node in state { visit(node, 0) }
    return result
  }
}
