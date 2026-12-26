import Compression
import Foundation
import GenmaiClient

// Deterministic ZIP32 archives for the fixed set of model assets.
enum ModelArchive {
  private static let crcTable: [UInt32] = (0..<256).map { n in
    var c = UInt32(n)
    for _ in 0..<8 { c = (c >> 1) ^ (c & 1 == 0 ? 0 : 0xedb8_8320) }
    return c
  }
  private static func crc(_ data: Data) -> UInt32 {
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      var value = UInt32.max
      for b in bytes { value = (value >> 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: value) ^ b)] }
      return ~value
    }
  }
  private static func deflate(_ data: Data) -> Data? {
    guard data.count > 32 else { return nil }
    var encoded = Data(count: data.count - 1)
    let n = encoded.withUnsafeMutableBytes { out in
      data.withUnsafeBytes { src -> Int in
        guard let dest = out.bindMemory(to: UInt8.self).baseAddress,
          let input = src.bindMemory(to: UInt8.self).baseAddress
        else { return 0 }
        return compression_encode_buffer(dest, out.count, input, src.count, nil, COMPRESSION_ZLIB)
      }
    }
    return n > 0 ? encoded.prefix(n) : nil
  }
  static func write(_ root: URL, version: String, compactWeights: Bool = false) throws {
    let fm = FileManager.default
    var names = [String]()
    for path in try fm.subpathsOfDirectory(atPath: root.path) {
      if compactWeights && path.hasSuffix("/weights/weight.bin") { continue }
      if try root.appending(path: path).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        names.append(path)
      }
    }
    let url = root.appending(path: "genmai-\(version)-coreml-int8.zip")
    try Data().write(to: url, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    var central = Data()
    for name in names.sorted() {
      let path = root.appending(path: name)
      let data = try Data(contentsOf: path, options: .mappedIfSafe)
      let compressed = deflate(data)
      let body = compressed ?? data
      let filename = Data(name.utf8)
      var fields = Data()
      fields.words(20, 0x800, compressed == nil ? 0 : 8, 0, 33)
      fields.dwords(crc(data), UInt32(body.count), UInt32(data.count))
      fields.words(UInt16(filename.count), 0)
      central.dwords(0x0201_4b50)
      central.words(20)
      central.append(fields)
      central.words(0, 0, 0)
      central.dwords(0, UInt32(try file.offset()))
      central.append(filename)
      var header = Data()
      header.dwords(0x0403_4b50)
      header.append(fields)
      header.append(filename)
      try file.write(contentsOf: header)
      try file.write(contentsOf: body)
    }
    var end = Data()
    end.dwords(0x0605_4b50)
    end.words(0, 0, UInt16(names.count), UInt16(names.count))
    end.dwords(UInt32(central.count), UInt32(try file.offset()))
    end.words(0)
    try file.write(contentsOf: central)
    try file.write(contentsOf: end)
  }
}
extension Data {
  fileprivate mutating func words(_ values: UInt16...) {
    for value in values { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
  }
  fileprivate mutating func dwords(_ values: UInt32...) {
    for value in values { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
  }
}
