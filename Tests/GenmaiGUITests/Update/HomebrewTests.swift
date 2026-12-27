import AppKit
import GenmaiClient
import SwiftUI
import Testing

@testable import GenmaiGUI

@MainActor
@Suite struct HomebrewTests {
  @Test func onlyManagedSystemInstallUsesHomebrew() throws {
    let prefix = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: prefix) }
    let bundle = URL(filePath: "/Library/Input Methods/Genmai.app", directoryHint: .isDirectory)
    let receipt = prefix.appending(path: "Caskroom/genmai/.metadata/INSTALL_RECEIPT.json")
    try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
    #expect(!GenmaiPackageInstaller.isHomebrewInstall(bundle: bundle, prefixes: [prefix]))
    try Data("{}".utf8).write(to: receipt)
    #expect(GenmaiPackageInstaller.isHomebrewInstall(bundle: bundle, prefixes: [prefix]))
    let personal = prefix.appending(path: "Library/Input Methods/Genmai.app")
    #expect(!GenmaiPackageInstaller.isHomebrewInstall(bundle: personal, prefixes: [prefix]))
  }

  @Test func managedInstallNeverFetchesOrInstallsAnAppUpdate() async {
    let settings = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: settings) }
    let model = GenmaiUpdateModel(settingsURL: settings, managedByHomebrew: true)
    model.fetcher = {
      Issue.record("Homebrew owns app updates")
      return nil
    }
    await model.checkIfAutomatic()
    await model.check()
    model.installUpdate()
    #expect(model.latest == .unknown)
    #expect(model.install == .idle)
    #expect(!FileManager.default.fileExists(atPath: settings.path))
  }

  @Test func copiesTheDisplayedCommandWithoutExecutingIt() {
    let clipboard = NSPasteboard.withUniqueName()
    defer { clipboard.releaseGlobally() }
    for (action, command) in [
      (HomebrewCommandView.Action.upgrade, "brew upgrade --cask genmai"),
      (.uninstall, "brew uninstall --cask genmai"),
    ] {
      #expect(action.copy(to: clipboard))
      #expect(clipboard.string(forType: .string) == command)
      let view = NSHostingView(rootView: HomebrewCommandView(action: action))
      #expect(view.fittingSize.height > 0)
    }
  }
}
