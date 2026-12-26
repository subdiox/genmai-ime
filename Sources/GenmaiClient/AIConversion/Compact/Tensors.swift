import CryptoKit
import Foundation

package struct ModelFileError: LocalizedError {
  package let errorDescription: String?
  package init(_ message: String) { errorDescription = message }
}

package struct Tensors {
  package struct Tensor: Decodable {
    let dtype: String
    package let shape: [Int]
    let dataOffsets: [Int]
  }
  let data: Data
  let start: Int
  package let entries: [String: Tensor]
  package init(_ url: URL, digest: String) throws {
    data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
      throw ModelFileError("Unsupported or damaged \(url.lastPathComponent)")
    }
    start = 8 + data.withUnsafeBytes { Int($0.loadUnaligned(as: UInt64.self)) }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    entries = try decoder.decode([String: Tensor].self, from: data[8..<start])
  }
  package func bytes(_ key: String) throws -> Data {
    guard let e = entries[key] else { throw ModelFileError("Missing \(key)") }
    return data[(start + e.dataOffsets[0])..<(start + e.dataOffsets[1])]
  }
  package func array<T>(_ key: String, _ type: T.Type) throws -> [T] {
    try bytes(key).withUnsafeBytes { Array($0.bindMemory(to: T.self)) }
  }
  package func floats(_ key: String) throws -> [Float] {
    switch entries[key]?.dtype {
    case "F32": return try array(key, Float.self)
    case "BF16": return try array(key, UInt16.self).map { Float(bitPattern: UInt32($0) << 16) }
    case "F16": return try array(key, Float16.self).map { Float($0) }
    default: throw ModelFileError("Expected floating point tensor \(key)")
    }
  }
}
package let compactLexDigest = GenmaiModelRelease.lexDigest
