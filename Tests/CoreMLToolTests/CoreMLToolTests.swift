import CryptoKit
import Foundation
import GenmaiClient
import Testing

@testable import genmai_coreml

struct CoreMLToolTests {
  @Test func roundTripArchive() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: root.appending(path: "reader.mlpackage/Data"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let files = ["reader.mlpackage/Data/weight.bin": Data(repeating: 41, count: 65536), "config.json": Data("{}".utf8)]
    for (path, bytes) in files { try bytes.write(to: root.appending(path: path)) }
    try ModelArchive.write(root, version: "2.1.2")
    let extracted = root.appending(path: "extracted")
    try ZipArchive.extract(root.appending(path: "genmai-2.1.2-coreml-int8.zip"), to: extracted)
    for (path, bytes) in files {
      let actual = try Data(contentsOf: extracted.appending(path: path))
      #expect(actual == bytes)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["GENMAI_COMPACT_CHECKPOINT"] != nil))
  func decodedMatricesMatchCUDA() throws {
    let path = try #require(ProcessInfo.processInfo.environment["GENMAI_COMPACT_CHECKPOINT"])
    let root = URL(fileURLWithPath: path)
    let bank = try Swift100(root)
    let expected = try JSONDecoder().decode(
      [String: String].self, from: Data(contentsOf: root.appending(path: "coreml/decoded_sha256.json")))
    #expect(expected.count == 99)
    for (key, digest) in expected {
      let values = try bank.decode(key)
      let hash = values.withUnsafeBytes { SHA256.hash(data: Data($0)) }
      #expect(hash.map { String(format: "%02x", $0) }.joined() == digest)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["GENMAI_COMPACT_CHECKPOINT"] != nil))
  func referenceWeights() throws {
    let path = try #require(ProcessInfo.processInfo.environment["GENMAI_COMPACT_CHECKPOINT"])
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    try export(URL(fileURLWithPath: path), root)
    let archive = root.appending(path: GenmaiModelRelease.coreMLArchiveName)
    let bytes = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
    let size = try #require(bytes)
    #expect(size < 100_000_000)
    let restored = root.appending(path: "restored")
    try ZipArchive.extract(archive, to: restored)
    try CoreMLWeights.restore(in: restored)
    for (name, digest) in [
      "reader": "5a977c11c60b1eac8df55422aafbc2e021918825c9869dba34c55ff3229e7a7a",
      "decoder": "e1aac791f43e72580513184582dfaf67962de7943be3f86a10e5bfda863975a9",
    ] {
      let relative = name + ".mlpackage/Data/com.apple.CoreML/weights/weight.bin"
      #expect(
        fm.contentsEqual(atPath: root.appending(path: relative).path, andPath: restored.appending(path: relative).path))
      let data = try Data(
        contentsOf: restored.appending(path: relative),
        options: .mappedIfSafe)
      #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest)
    }
  }
}
