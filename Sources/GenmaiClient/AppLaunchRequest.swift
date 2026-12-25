import Foundation
import GenmaiBase

/// Launch Services drops arguments and environment from sandboxed callers.
/// A single-use request in the shared profile identifies the next tool window.
public struct AppLaunchRequest: Codable, Sendable {
  public let mode: String
  public let errorType: String
  public let word: String?
  private var created = Date()
  private static var file: URL {
    URL(fileURLWithPath: SystemUtil.getUserProfileDirectory()).appendingPathComponent(".launch.json")
  }

  public init(mode: String, errorType: String = "", word: String? = nil) {
    self.mode = mode
    self.errorType = errorType
    self.word = mode == AppScreen.wordRegisterDialog.rawValue ? word : nil
  }

  public static var pending: Bool { FileManager.default.fileExists(atPath: file.path) }

  public func publish() throws {
    let temporary = Self.file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    let data = try JSONEncoder().encode(self)
    guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
    else { throw CocoaError(.fileWriteUnknown) }
    defer { try? FileManager.default.removeItem(at: temporary) }
    try FileManager.default.moveItem(at: temporary, to: Self.file)
  }

  public static func take() -> Self? {
    let claimed = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    do { try FileManager.default.moveItem(at: file, to: claimed) } catch { return nil }
    defer { try? FileManager.default.removeItem(at: claimed) }
    guard let data = try? Data(contentsOf: claimed),
      let request = try? JSONDecoder().decode(Self.self, from: data),
      abs(request.created.timeIntervalSinceNow) < 30
    else { return nil }
    return request
  }
}
