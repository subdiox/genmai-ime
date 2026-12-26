// AI conversion settings (not part of Mozc).
//
// Stored as a small JSON file in the user profile directory (`ai_conversion.json`, next to config1.db), so the
// Mozc Config proto and config1.db stay byte-compatible with Mozc. GenmaiApp's config dialog writes the file
// before it sends SET_CONFIG; the IME re-reads it when it receives the reload notification.

import Foundation
import GenmaiBase

public struct AIConversionSettings: Codable, Equatable, Sendable {
  /// AI conversion is off by default: the IME then behaves exactly like Mozc.
  public var enabled: Bool
  /// Maximum number of AI candidates (the AI top-1 plus alternatives) added to a segment's candidate list.
  public var candidateCount: Int
  /// The directory of the selected model; nil = `defaultModelDirectory(for: modelSize)`.
  public var modelDirectory: String?
  public var modelSize: AIModelSize { .default }
  /// Drops AI candidates that cannot be read as the input (`AIReadingChecker`). On by default; off only for
  /// evaluation.
  public var readingCheck: Bool
  /// Appends one line per AI conversion event to `<profile>/ai_debug.log` (`AIConversionDebugLog`). Off by
  /// default: the log contains the typed text and its left context.
  public var debugLog: Bool

  public static let defaultCandidateCount = 5
  public static let candidateCountRange = 1...10
  public init(
    enabled: Bool = false,
    candidateCount: Int = AIConversionSettings.defaultCandidateCount, modelDirectory: String? = nil,
    readingCheck: Bool = true,
    debugLog: Bool = false
  ) {
    self.enabled = enabled
    self.candidateCount = candidateCount
    self.modelDirectory = modelDirectory
    self.readingCheck = readingCheck
    self.debugLog = debugLog
  }

  enum CodingKeys: String, CodingKey {
    case enabled
    case candidateCount = "candidates"
    case modelDirectory = "model_directory"
    case readingCheck = "reading_check"
    case debugLog = "debug_log"
  }

  public init(from decoder: any Decoder) throws {
    // Every field is optional so that files written by older / newer versions still load.
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init()
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
    candidateCount = try c.decodeIfPresent(Int.self, forKey: .candidateCount) ?? candidateCount
    modelDirectory = try c.decodeIfPresent(String.self, forKey: .modelDirectory)
    if modelDirectory?.isEmpty == true {
      modelDirectory = nil
    }
    // Ignore the retired model_size preference and legacy explicit paths to the old model.
    if let path = modelDirectory, URL(filePath: path).lastPathComponent == "genmai-310M" {
      modelDirectory = nil
    }
    readingCheck = try c.decodeIfPresent(Bool.self, forKey: .readingCheck) ?? readingCheck
    debugLog = try c.decodeIfPresent(Bool.self, forKey: .debugLog) ?? debugLog
  }

  /// The values clamped to their valid ranges.
  public var sanitized: AIConversionSettings {
    var s = self
    s.candidateCount = min(
      max(s.candidateCount, Self.candidateCountRange.lowerBound), Self.candidateCountRange.upperBound)
    return s
  }

  // MARK: - Model location

  /// Model storage in the user profile (shared app group on iOS).
  public static var modelsDirectory: URL {
    URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory)
      .appending(path: "models", directoryHint: .isDirectory)
  }

  /// `models/genmai-90M`.
  public static func defaultModelDirectory(for size: AIModelSize) -> URL {
    modelsDirectory.appending(path: size.modelName, directoryHint: .isDirectory)
  }

  /// Where `size` is installed (`model_directory` overrides the selected model's).
  public func modelDirectory(for size: AIModelSize) -> URL {
    if size == modelSize, let modelDirectory {
      return URL(filePath: (modelDirectory as NSString).expandingTildeInPath, directoryHint: .isDirectory)
    }
    return Self.defaultModelDirectory(for: size)
  }

  /// The selected model's directory: the one the IME loads.
  public var resolvedModelDirectory: URL { modelDirectory(for: modelSize) }

  // MARK: - Persistence

  public static let fileName = "ai_conversion.json"

  /// `<user profile>/ai_conversion.json`.
  public static var fileURL: URL {
    URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory).appending(path: fileName)
  }

  /// Loads the settings; defaults if the file is missing or unreadable.
  public static func load(from url: URL = AIConversionSettings.fileURL) -> AIConversionSettings {
    guard let data = try? Data(contentsOf: url) else {
      return AIConversionSettings()
    }
    do {
      return try JSONDecoder().decode(AIConversionSettings.self, from: data).sanitized
    } catch {
      GenmaiLog.warning("Ignoring unreadable \(url.path): \(error)")
      return AIConversionSettings()
    }
  }

  /// Writes the settings atomically.
  public func save(to url: URL = AIConversionSettings.fileURL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(sanitized).write(to: url, options: .atomic)
  }
}

/// Whether the model files are present (checked without loading the model, so GenmaiApp does not need GenmaiAI), and
/// which release they are.
public enum AIModelStatus: Equatable, Sendable {
  /// `info`: nil when the model was not installed from a release (local export).
  case found(URL, info: GenmaiModelInfo?)
  case missing(URL, missingFiles: [String])

  /// The files every model needs; besides them its Core ML model (`genmai.mlmodelc`).
  public static let requiredFiles = [
    "config.json", "vocab.txt", "relwords.json", "lex.bin", AIModelInstaller.coreMLConfigFileName,
  ]

  public static func check(_ directory: URL) -> AIModelStatus {
    var missing = requiredFiles.filter {
      !FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
    }
    if !FileManager.default.fileExists(atPath: directory.appending(path: "genmai.mlmodelc").path) {
      missing.append("genmai.mlmodelc")
    }
    return missing.isEmpty
      ? .found(directory, info: GenmaiModelInfo.load(from: directory)) : .missing(directory, missingFiles: missing)
  }

  public var isFound: Bool {
    if case .found = self { return true }
    return false
  }

  /// The installed model; nil when none is installed or it is not known which.
  public var installedSize: AIModelSize? {
    if case .found(_, let info?) = self { return info.size }
    return nil
  }

  /// Whether to install `release`: the installed model is another one, or an older release of it (a model without
  /// release info counts as outdated).
  public func needsInstall(_ release: GenmaiModelRelease) -> Bool {
    guard case .found(_, let info?) = self else { return true }
    return info.size != release.info.size
      || GenmaiModelRelease.compareVersions(info.version, release.info.version) == .orderedAscending
  }

  /// Identifies the installed model (size and modification date of the Core ML model's files): changes when the
  /// model is replaced, so that the IME reloads it.
  public static func identity(_ directory: URL) -> String? {
    let names = requiredFiles + ["genmai.mlmodelc"]
    let parts = names.compactMap { name -> String? in
      guard
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appending(path: name).path),
        let size = attributes[.size] as? Int, let date = attributes[.modificationDate] as? Date
      else {
        return nil
      }
      return "\(name):\(size)-\(date.timeIntervalSinceReferenceDate)"
    }
    return parts.isEmpty ? nil : parts.joined(separator: ",")
  }
}
