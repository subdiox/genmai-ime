// Session evaluation only. Defer inference until the end of the typing burst.
import Foundation
import GenmaiClient
import Synchronization

final class MitsumeAugmenter: ConversionAugmenter {
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  private let pending = Mutex<[String]?>(nil)
  private let cache = Mutex<([String], [String])?>(nil)
  private let queue = DispatchQueue(label: "genmai.mitsume")

  private let advice = Mutex<AIDictionaryLoad?>(nil)
  private let preferDictionary: Bool

  init(worker: String, model: String, preferDictionary: Bool) throws {
    self.preferDictionary = preferDictionary
    process.executableURL = URL(filePath: worker)
    process.arguments = [model]
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    _ = try response()
  }

  deinit { try? input.fileHandleForWriting.close() }

  private func response() throws -> [String] {
    var data = Data()
    repeat {
      let chunk = output.fileHandleForReading.availableData
      guard !chunk.isEmpty else { throw CocoaError(.fileReadUnknown) }
      data.append(chunk)
    } while data.last != 10
    return try JSONDecoder().decode([String].self, from: data)
  }

  var status: AIConversionStatus { process.isRunning ? .ready : .failed("Worker exited") }
  func configure(_ settings: AIConversionSettings) {}
  func setDictionary(_ advice: AIDictionaryLoad?) {
    self.advice.withLock { $0 = advice }
  }
  func resultInfo(reading: String, context: String) -> AIResultInfo? { nil }
  func resultUpdate(reading: String, context: String) -> Task<Bool, Never>? { nil }

  func prepare(reading: String, context: String) {
    pending.withLock { $0 = [context, reading] }
  }

  func settle() async throws {
    if let key = pending.withLock({ $0 }), !key[1].isEmpty {
      _ = try await convert(reading: key[1], context: key[0], maxResults: 5)
    }
  }

  func readyResult(reading: String, context: String, maxResults: Int) -> [String]? {
    cache.withLock { entry in
      guard let entry, entry.0 == [context, reading] else { return nil }
      return Array(entry.1.prefix(maxResults))
    }
  }

  func convert(reading: String, context: String, maxResults: Int) async throws -> [String] {
    try Task.checkCancellation()
    let key = [context, reading]
    let scorer = await advice.withLock { $0 }?.value
    let texts: [String] = try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        continuation.resume(
          with: Result {
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(key) + Data([10]))
            let texts = try response()
            if preferDictionary, let top = texts.first, let scorer,
              let preferred = scorer.preferredSpelling(reading: reading, over: top, context: context)
            {
              return [preferred] + texts.filter { $0 != preferred }
            }
            return texts
          })
      }
    }
    try Task.checkCancellation()
    cache.withLock { $0 = (key, texts) }
    return Array(texts.prefix(maxResults))
  }
}
