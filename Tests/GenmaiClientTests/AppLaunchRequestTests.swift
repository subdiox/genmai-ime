import Foundation
import GenmaiBase
import GenmaiClient
import Testing

@Suite struct AppLaunchRequestTests {
  @Test func oneTimeLaunch() throws {
    try SystemUtil.withTempUserProfile { _ in
      let word = AppLaunchRequest(mode: AppScreen.wordRegisterDialog.rawValue, word: "玄米")
      try word.publish()
      #expect(AppLaunchRequest.pending)
      #expect(AppLaunchRequest.take()?.word == "玄米")
      #expect(AppLaunchRequest.take() == nil)
      let check = AppLaunchRequest(mode: GenmaiUpdateSettings.backgroundMode, word: "玄米")
      try check.publish()
      let request = try #require(AppLaunchRequest.take())
      #expect(request.mode == GenmaiUpdateSettings.backgroundMode)
      #expect(request.word == nil)
      #expect(!AppLaunchRequest.pending)
    }
  }
}
