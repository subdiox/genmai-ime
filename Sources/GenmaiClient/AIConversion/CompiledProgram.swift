import CoreML
import Foundation

package struct CompiledProgram {
  private let url: URL

  package init(_ url: URL) {
    self.url = url
  }

  package func load(_ name: String, units: MLComputeUnits = .cpuAndNeuralEngine) throws -> MLModel {
    let config = MLModelConfiguration()
    config.functionName = name
    config.computeUnits = units
    let cache = Bundle.main.bundleIdentifier.map {
      URL.cachesDirectory.appending(path: $0, directoryHint: .isDirectory)
    }
    return try Self.loadRecoveringFromEviction(in: cache) {
      try MLModel(contentsOf: url, configuration: config)
    }
  }

  // macOS may purge the app's caches while the ANE compiler is writing a
  // specialization. Core ML can surface this as an invalid function name.
  // Retry only if the cache was actually cleared during this load.
  static func loadRecoveringFromEviction<T>(
    in directory: URL?, wait: (TimeInterval) throws -> Void = waitForCache, load: () throws -> T
  ) throws -> T {
    let files = FileManager.default
    guard let directory else {
      try Task.checkCancellation()
      return try load()
    }
    let marker = directory.appending(path: ".genmai-\(UUID().uuidString)")
    defer { try? files.removeItem(at: marker) }
    var delays = [1.0, 2, 4, 8].makeIterator()
    while true {
      try Task.checkCancellation()
      try? files.createDirectory(at: directory, withIntermediateDirectories: true)
      let marked = files.createFile(atPath: marker.path, contents: nil)
      do {
        return try load()
      } catch {
        guard marked, !files.fileExists(atPath: marker.path) else { throw error }
        guard let delay = delays.next() else {
          throw ModelFileError("Core ML の準備中にキャッシュが繰り返し削除されました。ディスクの空き容量を確認してください。")
        }
        try wait(delay)
      }
    }
  }

  private static func waitForCache(_ seconds: TimeInterval) throws {
    // Cache deletion can occur in bursts. Keep cancellation responsive.
    for _ in 0..<Int(seconds * 10) {
      try Task.checkCancellation()
      Thread.sleep(forTimeInterval: 0.1)
    }
  }
}
