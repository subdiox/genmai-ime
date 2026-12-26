import CoreML
import CryptoKit
import Foundation
import GenmaiAI
import GenmaiClient

do {
  let args = CommandLine.arguments
  func url(_ i: Int) -> URL { URL(fileURLWithPath: args[i]) }
  if args.count == 4 && args[1] == "export" {
    try export(url(2), url(3))
  } else if args.count == 4 && args[1] == "install" {
    // Use the normal download verifier, staging and compilation on a local release candidate.
    let fm = FileManager.default
    let cache = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: cache) }
    let version = GenmaiModelRelease.modelVersionString
    let info = GenmaiModelInfo(
      version: version, repository: AIModelSize.default.repository, revision: "v\(version)-coreml")
    let files = cache.appending(path: info.repository.replacing("/", with: "_") + "@" + info.revision)
    try fm.createDirectory(at: files, withIntermediateDirectories: true)
    let items = try GenmaiModelRelease.fileNames.map { name in
      let path = files.appending(path: name)
      try fm.copyItem(at: url(2).appending(path: name), to: path)
      let data = try Data(contentsOf: path, options: .mappedIfSafe)
      let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
      return GenmaiModelRelease.File(name: name, size: Int64(data.count), checksum: .sha256(hash))
    }
    try await AIModelInstaller.install(GenmaiModelRelease(info: info, files: items), to: url(3), cacheDirectory: cache)
    { print($0) }
  } else if args.count == 3 && args[1] == "prepare" {
    for name in ["reader", "decoder"] {
      let compiled = url(2).appending(path: name + ".mlmodelc")
      if !FileManager.default.fileExists(atPath: compiled.path) {
        try FileManager.default.moveItem(
          at: MLModel.compileModel(at: url(2).appending(path: name + ".mlpackage")), to: compiled)
      }
    }
    try TreeDecoder(args[2], gpu: ProcessInfo.processInfo.environment["GENMAI_GPU"] == "1").prepare()
  } else if (5...6).contains(args.count) && args[1] == "convert" {
    print(try Hybrid(url(2), data: args[3]).convert(args[4], args.count == 6 ? args[5] : ""))
  } else if args.count == 6 && args[1] == "eval" {
    try benchmark(url(2), args[3], url(4), url(5))
  } else {
    throw ModelFileError(
      "Usage: genmai-coreml export SOURCE DEST | install EXPORT DEST | prepare MODEL | convert MODEL DATA READING [CONTEXT] | eval MODEL DATA INPUT OUTPUT"
    )
  }
} catch {
  FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
  exit(1)
}
