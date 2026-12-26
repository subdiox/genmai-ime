import CryptoKit
import Foundation
import GenmaiClient

func export(_ source: URL, _ destination: URL) throws {
  struct Manifest: Decodable { let version: String, sha256: [String: String] }
  let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: source.appending(path: "model.json")))
  let version = manifest.version
  guard version == "2.1.2" else { throw ModelFileError("Unsupported version") }
  let bank = try Swift100(source)
  let t = bank.tensors
  let fm = FileManager.default
  guard !fm.fileExists(atPath: destination.path) else { throw ModelFileError("Output already exists") }
  let dst = destination.deletingLastPathComponent().appending(path: UUID().uuidString)
  try fm.createDirectory(at: dst, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dst) }
  let names = [
    "config.json", "relwords.bin", "vocab.bin", "tokenizer.json", "tokenizer_config.json", "APACHE-2.0.txt",
    "TOHOKU.md", "bidirectional.json", "lex.safetensors", "NOTICE.md", "bank.bin", "layout.json", "small.safetensors",
  ]
  let checksums = try JSONDecoder().decode(
    [String: String].self, from: Data(contentsOf: source.appending(path: "sha256.json")))
  for name in names {
    let url = source.appending(path: name)
    if checksums[name] == nil {
      throw ModelFileError("Missing checksum for \(name)")
    }
    if let expected = name == "lex.safetensors" ? compactLexDigest : checksums[name] {
      guard try SHA256.hash(data: Data(contentsOf: url)).map({ String(format: "%02x", $0) }).joined() == expected else {
        throw ModelFileError("Invalid \(name)")
      }
    }
    try fm.copyItem(at: url, to: dst.appending(path: name))
  }
  let prefix = "read."
  var spec: [String: Any] = [
    "version": version, "format": "genmai-hybrid-2",
    "shortlist": try t.floats(prefix + "shortlist.weight"), "combine": try t.floats(prefix + "combine.weight"),
  ]
  for key in ["sentence", "reliability"] { spec[key] = try t.floats(key) }

  try JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]).write(
    to: dst.appending(path: "genmai_coreml.json"))
  guard let graphs = Bundle.module.resourceURL?.appending(path: "Graphs") else {
    throw ModelFileError("Missing graphs")
  }
  for name in ["reader", "decoder"] { try CoreMLWeights(bank).write(name, to: dst, graphs: graphs) }
  try ModelArchive.write(
    dst, version: version, compactWeights: true)
  try fm.moveItem(at: dst, to: destination)
}
