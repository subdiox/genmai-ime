import Foundation
import Testing

@testable import GenmaiClient

@Suite struct CompiledProgramTests {
  private struct LoadError: Error {}

  @Test(arguments: [0, 1, 3, 5])
  func retriesOnlyWhenEvicted(evictions: Int) throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var attempts = 0
    var delays = [TimeInterval]()
    do {
      let result = try CompiledProgram.loadRecoveringFromEviction(
        in: directory, wait: { delays.append($0) },
        load: {
          attempts += 1
          if attempts <= evictions {
            try FileManager.default.removeItem(at: directory)
            throw LoadError()
          }
          if evictions == 0 { throw LoadError() }
          return 42
        })
      #expect(evictions == 1 || evictions == 3)
      #expect(result == 42)
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    } catch is LoadError {
      #expect(evictions == 0)
    } catch is ModelFileError {
      #expect(evictions == 5)
    }
    #expect(delays == Array([1.0, 2, 4, 8].prefix(attempts - 1)))
    #expect(attempts == min(evictions + 1, 5))
  }
}
