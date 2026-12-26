import Foundation
import GenmaiClient

// Data slices retain the read-only file mapping. Never retain a pointer
// outside withUnsafeBytes, and account for nonzero slice start indices.
private struct Column<Element: FixedWidthInteger & BitwiseCopyable>: RandomAccessCollection {
  let bytes: Data
  var startIndex: Int { 0 }
  var endIndex: Int { bytes.count / MemoryLayout<Element>.stride }
  subscript(index: Int) -> Element {
    bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index * MemoryLayout<Element>.stride, as: Element.self) }
  }
}

/// Swift100 stores phrase classes in two-bit fields and word/context scores in delta-coded blocks.
struct CompactLexicon {
  private let contexts, ids: Column<UInt32>
  private let blocks, positions: Data
  private let entries, classes: Column<UInt8>
  private let ranks: Column<UInt16>
  let book: [Float]
  init(_ root: URL) throws {
    let t = try Tensors(root.appending(path: "lex.safetensors"), digest: compactLexDigest)
    contexts = Column(bytes: try t.bytes("contexts"))
    blocks = try t.bytes("blocks")
    positions = try t.bytes("jm_pos")
    ids = Column(bytes: try t.bytes("jm_id"))
    entries = Column(bytes: try t.bytes("entries"))
    classes = Column(bytes: try t.bytes("jm_bits"))
    ranks = Column(bytes: try t.bytes("ranks"))
    book = try t.floats("book")
  }
  func lookup(_ key: UInt64) -> Float {
    let target = UInt32(truncatingIfNeeded: key)
    func find(_ a: Slice<Column<UInt32>>) -> Int? {
      var lo = a.startIndex
      var hi = a.endIndex
      while lo < hi {
        let mid = (lo + hi) / 2
        if a[mid] == target { return mid }
        if a[mid] < target { lo = mid + 1 } else { hi = mid }
      }
      return nil
    }
    func position(_ i: Int) -> Int {
      positions.withUnsafeBytes { b in
        Int(b.loadUnaligned(fromByteOffset: 4 * (i >> 5), as: UInt32.self)) + Int(b[2049 * 4 + i])
      }
    }
    func block(_ i: Int) -> Int {
      blocks.withUnsafeBytes { b in
        Int(b.loadUnaligned(fromByteOffset: 4 * (i >> 6), as: UInt32.self))
          + Int(b.loadUnaligned(fromByteOffset: 1025 * 4 + i * 2, as: UInt16.self))
      }
    }
    let base: UInt64 = 1 << 50
    if key >= base {
      let group = Int((key - base) >> 32)
      guard group < 65536, let i = find(ids[position(group)..<position(group + 1)]) else { return 0 }
      return Float((classes[i / 4] >> (2 * (i % 4))) & 3)
    }
    let word = Int(key >> 32)
    guard word > 0, word < 65536, let index = find(contexts[...]) else { return 0 }
    let context = Int(ranks[index])
    var p = block(word)
    var rank = 0
    while p < block(word + 1) {
      let end = Int(entries[p]) + 256 * Int(entries[p + 1])
      let stop = p + 4 + Int(entries[p + 2]) + 256 * Int(entries[p + 3])
      p += 4
      if context > end {
        rank = end
        p = stop
        continue
      }
      while p < stop {
        var value = 0
        var shift = 0
        repeat {
          let b = Int(entries[p])
          p += 1
          value |= (b & 127) << shift
          if b < 128 { break }
          shift += 7
        } while p < stop
        rank += value >> 3
        if rank == context { return book[value & 7] }
        if rank > context { break }
      }
      break
    }
    return 0
  }
}
