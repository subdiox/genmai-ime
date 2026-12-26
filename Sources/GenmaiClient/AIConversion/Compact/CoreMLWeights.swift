import CryptoKit
import Foundation

// Blob order and alignment must match the offsets embedded in each ML Program.
package final class CoreMLWeights {
  var data = Data(count: 64)
  var count = 0
  let tensors: Swift100
  package init(_ tensors: Swift100) {
    self.tensors = tensors
  }
  func blob<T>(_ values: [T], type: UInt32 = 1) {
    count += 1
    data.append(Data(count: (64 - data.count % 64) % 64))
    let size = values.count * MemoryLayout<T>.stride
    let header: [UInt64] = [0xdead_beef | UInt64(type) << 32, UInt64(size), UInt64(data.count + 64), 0, 0, 0, 0, 0]
    header.withUnsafeBytes { data.append(contentsOf: $0) }
    values.withUnsafeBytes { data.append(contentsOf: $0) }
  }
  func half(_ name: String) throws { blob(try tensors.values(name).map { Float16($0) }) }
  func pair(_ name: String) throws {
    try half(name + ".weight")
    try half(name + ".bias")
  }
  func matrix(_ floats: [Float], width: Int = 768) {
    let values = floats.map { Float16($0) }
    var quantized = [Int8]()
    var scales = [Float16]()
    quantized.reserveCapacity(values.count)
    for start in stride(from: 0, to: values.count, by: width) {
      let row = values[start..<start + width]
      let scale = row.reduce(Float16(0)) { max($0, abs($1)) } / 127
      scales.append(scale)
      for value in row { quantized.append(scale == 0 ? 0 : Int8((value / scale).rounded(.toNearestOrEven))) }
    }
    blob(quantized, type: 4)
    blob(scales)
  }
  func reader() throws {
    let prefix = "read."
    let emb = prefix + "base.embeddings."
    matrix(try tensors.values(emb + "word_embeddings.weight"))
    try half(emb + "token_type_embeddings.weight")
    let pos = try tensors.values(emb + "position_embeddings.weight").map { Float16($0) }
    blob(Array(pos.prefix(32 * 768)))
    try pair(emb + "LayerNorm")
    for layer in 0..<12 {
      try Task.checkCancellation()
      let root = prefix + "base.encoder.layer.\(layer)."
      let qkv = try tensors.projection(layer, 0, reader: true)
      for (index, name) in [
        "attention.self.query", "attention.self.key", "attention.self.value", "attention.output.dense",
        "intermediate.dense", "output.dense",
      ].enumerated() {

        let size = 768 * 768
        let values =
          index < 3
          ? Array(qkv[index * size..<(index + 1) * size]) : try tensors.projection(layer, index - 2, reader: true)
        matrix(values, width: index == 5 ? 2304 : 768)
        try half(root + name + ".bias")
        if index == 3 { try pair(root + "attention.output.LayerNorm") }
      }
      try pair(root + "output.LayerNorm")
    }
    try half(prefix + "head.weight")
    for n in [12, 16, 64, 16] { blob(Array(pos.prefix(n * 768))) }
  }
  func decoder() throws {
    let prefix = "gen.transformer."
    for name in ["wte", "wpe"] { matrix(try tensors.values(prefix + name + ".weight")) }
    for layer in 0..<12 {
      try Task.checkCancellation()
      let root = prefix + "h.\(layer)."
      for (i, name) in ["attn.c_attn", "attn.c_proj", "mlp.c_fc", "mlp.c_proj"].enumerated() {
        if i == 0 || i == 2 { try pair(root + (i == 0 ? "ln_1" : "ln_2")) }
        matrix(try tensors.projection(layer, i, reader: false), width: i == 3 ? 3072 : 768)
        try half(root + name + ".bias")
      }
    }
    try pair(prefix + "ln_f")
    blob([Float16](repeating: 0, count: 6000))
  }
  package func write(_ name: String, to destination: URL, graphs: URL? = nil) throws {
    if name == "decoder" { try decoder() } else { try reader() }
    data.withUnsafeMutableBytes { $0.storeBytes(of: UInt64(count) | (2 << 32), as: UInt64.self) }
    let root = destination.appending(path: name + ".mlpackage")
    let dir = root.appending(path: "Data/com.apple.CoreML")

    let fm = FileManager.default
    try fm.createDirectory(at: dir.appending(path: "weights"), withIntermediateDirectories: true)
    if let graphs {
      try fm.copyItem(at: graphs.appending(path: "Manifest.json"), to: root.appending(path: "Manifest.json"))
      try fm.copyItem(at: graphs.appending(path: name + ".mlmodel"), to: dir.appending(path: "model.mlmodel"))
    }
    try data.write(to: dir.appending(path: "weights/weight.bin"))
  }

  // The portable archive shares a single compact checkpoint between both ML Programs.
  // Expand one at a time so the installer never holds both INT8 buffers.
  package static func restore(in root: URL) throws {
    let tensors = try Swift100(root)
    for (name, graphDigest) in [
      ("reader", "53335d751358fcc6982b2cc2b3570a4194eca85ff920baf7c5e4a5e7e45ecd06"),
      ("decoder", "2213a7f6c576f2598adf539c072423874cf55b58efd6f84f8a1a30da1baf9347"),
    ] {
      try Task.checkCancellation()
      let graph = try Data(contentsOf: root.appending(path: name + ".mlpackage/Data/com.apple.CoreML/model.mlmodel"))
      guard SHA256.hash(data: graph).map({ String(format: "%02x", $0) }).joined() == graphDigest else {
        throw AIModelInstallError.checksum(name)
      }
      try autoreleasepool { try CoreMLWeights(tensors).write(name, to: root) }
    }
  }
}
