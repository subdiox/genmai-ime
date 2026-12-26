import CryptoKit
import Foundation

// The offsets and dimensions below are trusted only after both the layout
// and its byte bank have matched the pinned v2.1.2 checkpoint.
package struct Swift100 {
  package let tensors: Tensors
  let bank: Data
  let layout: [String: [Int]]
  package init(_ root: URL) throws {
    func checked(_ name: String, _ digest: String) throws -> Data {
      let bytes = try Data(contentsOf: root.appending(path: name), options: .alwaysMapped)
      guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
        throw ModelFileError("Invalid " + name)
      }
      return bytes
    }
    bank = try checked("bank.bin", "fb89bf0e1eaa51ff35b423d6941b4c86e4f05b7a6b00e5a0a219a30e130f9a1a")
    tensors = try Tensors(
      root.appending(path: "small.safetensors"),
      digest: "fe89dc50e193bbc2c0b447db8fdff7910afafeaa34567917c3643ca1f1a7a53c")
    let raw = try checked("layout.json", "0681cd8d34bc4033c8ce3b3b7cad6b18248fb3b4819d6137ba4d8b65ba2112b5")
    guard let entries = try JSONSerialization.jsonObject(with: raw) as? [String: [Any]] else {
      throw ModelFileError("Invalid layout")
    }
    var map = [String: [Int]]()
    for (key, row) in entries {
      guard let start = row[0] as? Int else { throw ModelFileError(key) }
      if let parts = row[2] as? [String: [Int]] {
        for (name, var p) in parts {
          p[0] += start
          map[key + "." + name] = p
        }
      } else {
        map[key] = [start] + (row[2] as? [Int] ?? [])
      }
    }
    layout = map
  }

  package func decode(_ key: String) throws -> [Float] {
    guard let p = layout[key] else { throw ModelFileError("Unknown matrix " + key) }
    return bank.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let base = p[0]
      func u16(_ i: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: base + i, as: UInt16.self)) }
      func u32(_ i: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: base + i, as: UInt32.self) }
      if key == "words" {
        let n = 6930 * 768
        return (0..<n).map { i in
          let code = Int(raw[base + i / 2] >> (4 * (i % 2))) & 15
          let group = Int(raw[base + n / 2 + i / 32])
          return Float(bitPattern: u32(n / 2 + n / 32 + 4 * (group * 16 + code)))
        }
      }
      let n = p[1]
      let width = p[2]
      let old = p[3]
      let scale = p[4]
      let lut = p[5]
      let cols = p[6]
      let patch = p[7]
      let bits = p[9]
      var out = [Float](repeating: 0, count: n)
      for i in 0..<n {
        let group: Int
        let code: Int
        if bits == 6 {
          let j = i * 6 / 8
          let shift = i * 6 % 8
          code = (u16(j) >> shift) & 63
          group = i / 32
        } else {
          code = Int(raw[base + i / 2] >> (4 * (i % 2))) & 15
          group = cols == 0 ? i / 64 : (i / width * old + u16(cols + 2 * (i % width))) / 64
        }
        let index = (Int(raw[base + scale + group]) << bits) + code
        out[i] = Float(bitPattern: UInt32(u16(lut + index * 2)) << 16)
      }
      for j in 0..<p[8] { out[Int(u32(patch + j * 8))] = Float(bitPattern: u32(patch + j * 8 + 4) << 16) }
      return out
    }
  }

  func values(_ key: String) throws -> [Float] {
    switch key {
    case "read.base.embeddings.word_embeddings.weight": return try decode("words")
    case "gen.transformer.wte.weight": return try decode("wte")
    case "gen.transformer.wpe.weight": return try decode("wpe")
    default: break
    }
    var f = try tensors.floats(key)
    if key == "read.head.weight" || (key.hasPrefix("read.") && key.hasSuffix(".bias") && !key.contains("LayerNorm")) {
      f = f.map {
        let b = $0.bitPattern
        return Float(bitPattern: (b &+ 0x7fff &+ ((b >> 16) & 1)) & 0xffff_0000)
      }
    }
    if key == "read.base.encoder.layer.11.intermediate.dense.bias" { f += Array(repeating: 0, count: 16) }
    return f
  }

  func projection(_ layer: Int, _ part: Int, reader: Bool) throws -> [Float] {
    let key = "\(reader ? 1:0).\(layer)." + ["qkv", "ao", "fc", "mo"][part]
    let values = try decode(key)
    guard let cols = layout[key]?[2] else { throw ModelFileError(key) }
    let rows = values.count / cols
    // The existing ML Program has 2304 channels. Zero both sides of the
    // removed 16 channels, keeping the corrected output bias intact.
    let stride = rows == 2288 ? 2304 : rows
    var out = [Float](repeating: 0, count: stride * (cols == 2288 ? 2304 : cols))
    for i in 0..<rows { for j in 0..<cols { out[j * stride + i] = values[i * cols + j] } }
    return out
  }
}
