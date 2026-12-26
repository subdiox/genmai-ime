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

  public static let coreMLArchiveName = "model-bert-coreml.zip"
  public static let coreMLFormat = "genmai-bert-2"
  public static let fileNames = ["config.json", "vocab.txt", "relwords.json", coreMLArchiveName]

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
    return version(ofTag: String(tag.dropLast("-coreml".count)))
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
      json["model_type"] as? String == "bert", json["architectures"] as? [String] == ["Converter"],
      json["hidden_act"] as? String == "gelu"
    else { return false }
    let dimensions = [
      "num_hidden_layers": 12, "num_attention_heads": 12, "hidden_size": 768,
      "intermediate_size": 2304, "vocab_size": 6930, "max_position_embeddings": 64, "type_vocab_size": 2,
      "pad_token_id": 0,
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
  /// (each one atomically); other files are left alone. Honors task cancellation.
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
    let extracted = downloads.appending(path: "coreml", directoryHint: .isDirectory)
    try? fm.removeItem(at: extracted)
    try ZipArchive.extract(downloads.appending(path: GenmaiModelRelease.coreMLArchiveName), to: extracted)
    let config = extracted.appending(path: coreMLConfigFileName)
    guard let data = try? Data(contentsOf: config), GenmaiModelRelease.isSupportedCoreML(config: data) else {
      throw AIModelInstallError.badModel("\(GenmaiModelRelease.coreMLArchiveName) is not a model this IME runs")
    }
    let package = extracted.appending(path: "genmai.mlpackage")
    let lex = extracted.appending(path: "lex.bin")
    guard let spec = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      spec["version"] as? String == release.info.version,
      let count = spec["entries"] as? Int, (1...100_000_000).contains(count),
      (spec["shortlist"] as? [NSNumber])?.count == 16, (spec["combine"] as? [NSNumber])?.count == 24,
      try lex.resourceValues(forKeys: [.fileSizeKey]).fileSize == count * 12
    else { throw AIModelInstallError.badModel("v2 ranking tables") }
    progress(.installing)
    let compiled = try await MLModel.compileModel(at: package)
    defer { try? fm.removeItem(at: compiled) }
    let target = staging.appending(path: "genmai.mlmodelc")
    try fm.moveItem(at: compiled, to: target)
    try fm.moveItem(at: config, to: staging.appending(path: coreMLConfigFileName))
    try fm.moveItem(at: lex, to: staging.appending(path: "lex.bin"))
    for file in files.dropLast() {
      try fm.copyItem(at: downloads.appending(path: file.name), to: staging.appending(path: file.name))
    }
    try release.info.save(to: staging)
    progress(.preparing)
    for name in ["score16", "main", "score64"] {
      try Task.checkCancellation()
      let options = MLModelConfiguration()
      options.functionName = name
      _ = try await MLModel.load(contentsOf: target, configuration: options)
    }
    try Task.checkCancellation()
    for name in installedFiles {
      try replace(directory.appending(path: name), with: staging.appending(path: name))
    }
    for name in legacyFiles(in: directory) { try? fm.removeItem(at: directory.appending(path: name)) }
    try? fm.removeItem(at: downloads)
  }

  public static let coreMLConfigFileName = "genmai_coreml.json"

  /// Remove the old tokenizer and split packages only after the v2 installation succeeds.
  private static func legacyFiles(in directory: URL) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter {
      $0 == "tokenizer.json" || $0 == "genmai.mlpackage"
        || $0.wholeMatch(of: /genmai_[0-9]+\.(mlmodelc|mlpackage)/) != nil
    }
  }

  static let installedFiles = AIModelStatus.requiredFiles + ["genmai.mlmodelc", GenmaiModelInfo.fileName]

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

  private static func replace(_ target: URL, with source: URL) throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: target.path) {
      _ = try fm.replaceItemAt(target, withItemAt: source)
    } else {
      try fm.moveItem(at: source, to: target)
    }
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
