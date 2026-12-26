// Genmai v2 distribution. 1.x ignores the -coreml tags and does not recognize the archive name.
import CoreML
import Foundation
import GenmaiBase

/// The legacy directory name is kept so existing installations can be updated in place.
public enum AIModelSize: String, Codable, CaseIterable, Sendable {
  case small
  public static let `default` = AIModelSize.small
  public var repository: String { "subdiox/genmai-90M" }
  public var modelName: String { "genmai-90M" }

  public init?(repository: String) {
    guard repository == Self.default.repository else { return nil }
    self = .default
  }
}

/// Which model release is installed (`genmai_model.json` in the model directory).
public struct GenmaiModelInfo: Codable, Equatable, Sendable {
  public var version: String
  public var repository: String
  public var revision: String

  public init(version: String, repository: String, revision: String) {
    self.version = version
    self.repository = repository
    self.revision = revision
  }

  /// The model of the release; nil for a repository this version does not know.
  public var size: AIModelSize? { AIModelSize(repository: repository) }

  public static let fileName = "genmai_model.json"

  /// The info of the model in `directory`; nil when it was not installed from a release (e.g. by
  /// a locally compiled export).
  public static func load(from directory: URL) -> GenmaiModelInfo? {
    guard let data = try? Data(contentsOf: directory.appending(path: fileName)) else { return nil }
    return try? JSONDecoder().decode(GenmaiModelInfo.self, from: data)
  }

  public func save(to directory: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(self).write(to: directory.appending(path: Self.fileName), options: .atomic)
  }
}

/// A model release on Hugging Face (a v2.Y.Z-coreml tag of a model repository), with the files the IME installs (config,
/// vocabulary, related words and the Core ML archive) and their checksums, as listed by the Hugging Face API.
public struct GenmaiModelRelease: Equatable, Sendable {
  public struct File: Equatable, Sendable {
    public enum Checksum: Equatable, Sendable {
      /// LFS files: sha256 of the content.
      case sha256(String)
      /// Regular files: the git blob id (sha1 of "blob <size>\0" + content).
      case gitBlob(String)
    }

    public var name: String
    public var size: Int64
    public var checksum: Checksum

    public init(name: String, size: Int64, checksum: Checksum) {
      self.name = name
      self.size = size
      self.checksum = checksum
    }
  }

  public var info: GenmaiModelInfo
  public var files: [File]

  public init(info: GenmaiModelInfo, files: [File]) {
    self.info = info
    self.files = files
  }

  public static let modelVersionString = "2.1.2"
  public static let coreMLArchiveName = "genmai-\(modelVersionString)-coreml-int8.zip"
  public static let coreMLFormat = "genmai-hybrid-2"
  public static let fileNames = ["config.json", coreMLArchiveName]
  package static let lexDigest = "8a75d4becd5fa0ff6b09f348cc3b98acc76c1010b9fd7f833df503160dd00e11"
  package static let treeLengths = [32, 64, 80, 96, 128, 160, 192, 256, 512, 1024]
  package static let functions = [
    "reader": ["score12", "score16", "main", "views", "views32", "views64", "score64"],
    "decoder": treeLengths.map { "tree" + String($0) },
  ]

  public var downloadSize: Int64 { files.reduce(0) { $0 + $1.size } }

  public func url(of file: File) -> URL {
    URL(validLiteral: "https://huggingface.co").appending(
      path: "\(info.repository)/resolve/\(info.revision)/\(file.name)")
  }

  // MARK: - Hugging Face API

  /// The newest release this IME can run: the release tags (v2.Y.Z-coreml) newest first, the first whose config.json
  /// `isCompatible` and that has `fileNames`.
  public static func latest(repository: String, session: URLSession = .shared) async throws
    -> GenmaiModelRelease
  {
    let refs = try await fetch(apiURL(repository, "refs"), name: "release list", session: session)
    let tags = try releaseTags(refs)
    guard !tags.isEmpty else { throw AIModelInstallError.noRelease(repository) }
    for (version, tag) in tags {
      guard let release = try? await fetch(repository: repository, tag: tag, version: version, session: session) else {
        continue  // e.g. a release without the Core ML model
      }
      let config = try await Self.fetch(
        release.url(of: release.files[0]), name: "config.json of \(tag)", session: session)  // files[0]: config.json
      if isCompatible(config: config) {
        return release
      }
    }
    throw AIModelInstallError.noRelease(repository)
  }

  /// The release with tag `tag` (its file list).
  public static func fetch(
    repository: String, tag: String, version: String? = nil, session: URLSession = .shared
  ) async throws -> GenmaiModelRelease {
    guard let parsed = Self.modelVersion(ofTag: tag), version == nil || version == parsed else {
      throw AIModelInstallError.noRelease(repository)
    }
    let tree = try await fetch(apiURL(repository, "tree/\(tag)"), name: "file list of \(tag)", session: session)
    return GenmaiModelRelease(
      info: GenmaiModelInfo(version: parsed, repository: repository, revision: tag), files: try files(tree))
  }

  static func apiURL(_ repository: String, _ path: String) -> URL {
    URL(validLiteral: "https://huggingface.co/api/models").appending(path: "\(repository)/\(path)")
  }

  private static func fetch(_ url: URL, name: String, session: URLSession) async throws -> Data {
    let (data, response) = try await session.data(from: url)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw AIModelInstallError.download(name, status: status) }
    return data
  }

  /// A separate tag namespace keeps v2 out of the 1.x release list.
  static func modelVersion(ofTag tag: String, appVersion: String = VersionDef.kProductVersion) -> String? {
    guard tag.hasPrefix("v2."), tag.hasSuffix("-coreml"),
      compareVersions(appVersion, "2.0.0") != .orderedAscending
    else { return nil }
    return tag == "v\(modelVersionString)-coreml" ? modelVersionString : nil
  }

  /// Plain semantic versions are also used by GitHub app updates.
  static func version(ofTag tag: String) -> String? {
    let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, parts.allSatisfy({ Int($0) != nil && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else {
      return nil
    }
    return version
  }

  /// Orders versions "1.10.0" > "1.9.2".
  public static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }
    let y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) {
      let p = i < x.count ? x[i] : 0
      let q = i < y.count ? y[i] : 0
      if p != q { return p < q ? .orderedAscending : .orderedDescending }
    }
    return .orderedSame
  }

  /// The release tags of a `/api/models/<repo>/refs` response, newest first: (version, tag).
  static func releaseTags(_ refs: Data) throws -> [(version: String, tag: String)] {
    guard let json = try JSONSerialization.jsonObject(with: refs) as? [String: Any],
      let tags = json["tags"] as? [[String: Any]]
    else {
      throw AIModelInstallError.badResponse("refs")
    }
    let releases = tags.compactMap { t -> (version: String, tag: String)? in
      guard let name = t["name"] as? String, let v = modelVersion(ofTag: name) else { return nil }
      return (v, name)
    }
    return releases.sorted { compareVersions($0.version, $1.version) == .orderedDescending }
  }

  /// The files to install from a `/api/models/<repo>/tree/<rev>` response (`fileNames`).
  static func files(_ tree: Data) throws -> [File] {
    let entries = try fileEntries(tree)
    return try fileNames.map { name in
      guard let e = entries[name] else { throw AIModelInstallError.badResponse("\(name) is missing in the release") }
      return try file(name, e)
    }
  }

  /// The files (not directories) of a tree response by path.
  private static func fileEntries(_ tree: Data) throws -> [String: [String: Any]] {
    guard let entries = try JSONSerialization.jsonObject(with: tree) as? [[String: Any]] else {
      throw AIModelInstallError.badResponse("tree")
    }
    var files: [String: [String: Any]] = [:]
    for e in entries where e["type"] as? String == "file" {
      if let path = e["path"] as? String { files[path] = e }
    }
    return files
  }

  private static func file(_ name: String, _ e: [String: Any]) throws -> File {
    guard let size = (e["size"] as? NSNumber)?.int64Value else {
      throw AIModelInstallError.badResponse("no size for \(name)")
    }
    if let lfs = e["lfs"] as? [String: Any], let sha = lfs["oid"] as? String {
      return File(name: name, size: (lfs["size"] as? NSNumber)?.int64Value ?? size, checksum: .sha256(sha))
    }
    guard let oid = e["oid"] as? String else { throw AIModelInstallError.badResponse("no checksum for \(name)") }
    return File(name: name, size: size, checksum: .gitBlob(oid))
  }

  /// Whether this IME runs a Core ML package with this `genmai_coreml.json`.
  public static func isSupportedCoreML(config: Data) -> Bool {
    guard let json = try? JSONSerialization.jsonObject(with: config) as? [String: Any] else { return false }
    return json["format"] as? String == coreMLFormat
  }

  public static func isCompatible(config: Data) -> Bool {
    guard let json = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
      json["model_type"] as? String == "gpt2", json["architectures"] as? [String] == ["Converter"],
      json["genmai_prompt_format"] as? String == "zenzlc-dict1",
      json["genmai_version"] as? String == modelVersionString,
      json["genmai_variant"] as? String == "swift100", json["genmai_lexicon"] as? String == "lex.safetensors"
    else { return false }
    let dimensions = [
      "n_layer": 12, "n_head": 12, "n_embd": 768, "n_positions": 1024, "vocab_size": 6000, "bos_token_id": 2,
      "eos_token_id": 3,
    ]
    return dimensions.allSatisfy { json[$0.key] as? Int == $0.value }
  }
}

public enum AIModelInstallError: Error, Equatable, CustomStringConvertible {
  case download(String, status: Int)
  case checksum(String)
  case badModel(String)
  case badResponse(String)
  case noRelease(String)

  public var description: String {
    switch self {
    case .download(let file, let status): "downloading \(file) failed (HTTP \(status))"
    case .checksum(let file): "\(file) is damaged (checksum mismatch)"
    case .badModel(let message): "unsupported model file: \(message)"
    case .badResponse(let message): "unexpected answer from Hugging Face: \(message)"
    case .noRelease: "No compatible model release is available yet."
    }
  }
}

public enum AIModelInstaller {
  public enum Phase: Equatable, Sendable {
    case downloading(received: Int64, total: Int64)
    case verifying
    case installing
    /// Open all fixed-length functions before making the model available.
    case preparing
  }

  /// Downloaded files are kept here until the installation succeeded (an interrupted installation reuses the
  /// files that were complete).
  public static var cacheDirectory: URL {
    URL.cachesDirectory.appending(path: "Genmai/download", directoryHint: .isDirectory)
  }

  /// Downloads `release` and installs it into `directory`. Only the model's own files in `directory` are replaced
  /// after verification. Preparation failure or cancellation restores the previous model.
  public static func install(
    _ release: GenmaiModelRelease, to directory: URL,
    cacheDirectory: URL = AIModelInstaller.cacheDirectory, progress: @escaping @Sendable (Phase) -> Void = { _ in }
  ) async throws {
    guard GenmaiModelRelease.modelVersion(ofTag: release.info.revision) == release.info.version,
      release.files.map(\.name) == GenmaiModelRelease.fileNames
    else {
      throw AIModelInstallError.badModel("Genmai 2 requires a v2 Core ML release")
    }
    let files = release.files
    let fm = FileManager.default
    let downloads = cacheDirectory.appending(
      path: "\(release.info.repository.replacing("/", with: "_"))@\(release.info.revision)",
      directoryHint: .isDirectory)
    try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
    let total = release.downloadSize
    var done: Int64 = 0
    for file in files {
      let local = downloads.appending(path: file.name)
      if !isComplete(local, file) {
        try? fm.removeItem(at: local)
        let base = done
        try await FileDownload.download(
          release.url(of: file), to: local, failure: { AIModelInstallError.download(file.name, status: $0) },
          progress: { received in progress(.downloading(received: base + received, total: total)) })
      }
      done += file.size
      progress(.downloading(received: done, total: total))
    }
    progress(.verifying)
    for file in files {
      let local = downloads.appending(path: file.name)
      guard try await checksum(of: local, file.checksum) else {
        try? fm.removeItem(at: local)
        throw AIModelInstallError.checksum(file.name)
      }
    }
    guard GenmaiModelRelease.isCompatible(config: try Data(contentsOf: downloads.appending(path: "config.json"))) else {
      throw AIModelInstallError.badModel("config.json of \(release.info.revision) is not a model this IME can run")
    }
    try Task.checkCancellation()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let staging = directory.appending(path: ".install-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: staging) }
    let extracted = staging.appending(path: "coreml", directoryHint: .isDirectory)
    try ZipArchive.extract(downloads.appending(path: GenmaiModelRelease.coreMLArchiveName), to: extracted)
    let config = extracted.appending(path: coreMLConfigFileName)
    guard let data = try? Data(contentsOf: config), GenmaiModelRelease.isSupportedCoreML(config: data) else {
      throw AIModelInstallError.badModel("\(GenmaiModelRelease.coreMLArchiveName) is not a model this IME runs")
    }
    guard let spec = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      spec["version"] as? String == release.info.version, spec["entries"] == nil,
      (spec["shortlist"] as? [NSNumber])?.count == 16, (spec["combine"] as? [NSNumber])?.count == 24,
      (spec["reliability"] as? [NSNumber])?.count == 50, (spec["sentence"] as? [NSNumber])?.count == 6,
      try Data(contentsOf: extracted.appending(path: "config.json"))
        == Data(contentsOf: downloads.appending(path: "config.json"))
    else { throw AIModelInstallError.badModel("v2.1.2 ranking tables or configuration") }
    for (name, digest) in [
      "lex.safetensors": GenmaiModelRelease.lexDigest,
      "tokenizer.json": "5f47a842d17ec6211bf243fc2f32b6ee12c9cbc00e68f9bbfdfd550b584c1838",
      "relwords.bin": "f518b10070b5e8664994f34b04c2a8ac451303a941c6aaca1fc8d53c9fdc7a7e",
      "vocab.bin": "b35d33eaeba6656bebe218266290368f4fa6221fa91204dc0f70234a72a872ae",
    ] {
      guard try await checksum(of: extracted.appending(path: name), .sha256(digest)) else {
        throw AIModelInstallError.checksum(name)
      }
    }
    progress(.installing)
    try CoreMLWeights.restore(in: extracted)
    for name in AIModelStatus.requiredFiles where !name.hasSuffix(".mlmodelc") {
      try fm.moveItem(at: extracted.appending(path: name), to: staging.appending(path: name))
    }
    for name in ["reader", "decoder"] {
      try Task.checkCancellation()
      let compiled = try await MLModel.compileModel(at: extracted.appending(path: name + ".mlpackage"))
      defer { try? fm.removeItem(at: compiled) }
      try fm.moveItem(at: compiled, to: staging.appending(path: name + ".mlmodelc"))
    }
    try release.info.save(to: staging)
    progress(.preparing)
    try await publish(staging, to: directory) {
      #if os(macOS)
        if Bundle.main.bundleIdentifier == "io.github.subdiox.genmai.inputmethod.Japanese.Tool" {
          // Core ML caches compiled functions per executable. Prepare them in the IME's sandbox.
          let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
          let process = Process()
          process.executableURL = contents.appending(path: "MacOS/GenmaiIME")
          process.arguments = ["--prepare_model", directory.path]
          try Task.checkCancellation()
          try process.run()
          let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
              DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                continuation.resume(returning: process.terminationStatus)
              }
            }
          } onCancel: {
            if process.isRunning { process.terminate() }
          }
          try Task.checkCancellation()
          guard status == 0 else { throw AIModelInstallError.badModel("IME preparation failed (\(status))") }
          return
        }
      #endif
      try prepareFunctions(at: directory)
    }
    for name in legacyFiles(in: directory) { try? fm.removeItem(at: directory.appending(path: name)) }
    try? fm.removeItem(at: downloads)
  }

  package static func prepareFunctions(at directory: URL) throws {
    for (model, functions) in GenmaiModelRelease.functions {
      let program = CompiledProgram(directory.appending(path: model + ".mlmodelc"))
      for name in functions {
        try Task.checkCancellation()
        try autoreleasepool {
          do {
            _ = try program.load(name)
          } catch {
            throw ModelFileError("\(model).\(name): \(error.localizedDescription)")
          }
        }
      }
    }
  }

  public static let coreMLConfigFileName = "genmai_coreml.json"

  /// Remove obsolete packages only after the v2 installation succeeds.
  static func legacyFiles(in directory: URL) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter {
      ["genmai.mlpackage", "genmai.mlmodelc", "lex.bin", "vocab.txt", "relwords.json"].contains($0)
        || $0.wholeMatch(of: /genmai_[0-9]+\.(mlmodelc|mlpackage)/) != nil
    }
  }

  static let installedFiles = AIModelStatus.requiredFiles + [GenmaiModelInfo.fileName]

  /// Removes the model from `directory`: only the model's own files; the directory itself only if nothing else
  /// is left in it. Also drops downloads kept from an interrupted installation.
  public static func uninstall(from directory: URL, cacheDirectory: URL = AIModelInstaller.cacheDirectory) throws {
    let fm = FileManager.default
    for name in installedFiles + legacyFiles(in: directory) {
      let url = directory.appending(path: name)
      if fm.fileExists(atPath: url.path) {
        try fm.removeItem(at: url)
      }
    }
    if let rest = try? fm.contentsOfDirectory(atPath: directory.path), rest.allSatisfy({ $0 == ".DS_Store" }) {
      try? fm.removeItem(at: directory)
    }
    try? fm.removeItem(at: cacheDirectory)
  }

  // Preserve unrelated files in custom model directories and roll back a failed replacement.
  static func publish(_ staging: URL, to directory: URL, prepare: () async throws -> Void) async throws {
    let fm = FileManager.default
    let backup = directory.appending(path: ".backup-" + UUID().uuidString)
    try fm.createDirectory(at: backup, withIntermediateDirectories: false)
    var previous = [String]()
    var installed = [String]()
    do {
      // Keep the configuration unavailable until Core ML has warmed the final paths.
      let ordered = [coreMLConfigFileName] + installedFiles.filter { $0 != coreMLConfigFileName }
      for name in ordered {
        let target = directory.appending(path: name)
        if fm.fileExists(atPath: target.path) {
          try fm.moveItem(at: target, to: backup.appending(path: name))
          previous.append(name)
        }
      }
      for name in ordered.dropFirst() {
        try fm.moveItem(at: staging.appending(path: name), to: directory.appending(path: name))
        installed.append(name)
      }
      try await prepare()
      try Task.checkCancellation()
      try fm.moveItem(
        at: staging.appending(path: coreMLConfigFileName), to: directory.appending(path: coreMLConfigFileName))
    } catch {
      for name in installed { try fm.removeItem(at: directory.appending(path: name)) }
      for name in previous.reversed() {
        try fm.moveItem(at: backup.appending(path: name), to: directory.appending(path: name))
      }
      try? fm.removeItem(at: backup)
      throw error
    }
    try? fm.removeItem(at: backup)
  }

  private static func isComplete(_ url: URL, _ file: GenmaiModelRelease.File) -> Bool {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    return size == file.size
  }

  /// Whether the file at `url` has `checksum`.
  static func checksum(of url: URL, _ checksum: GenmaiModelRelease.File.Checksum) async throws -> Bool {
    switch checksum {
    case .sha256(let expected):
      return try await FileDownload.sha256(of: url) == expected.lowercased()
    case .gitBlob(let expected):
      return try await FileDownload.gitBlobSHA1(of: url) == expected.lowercased()
    }
  }
}
