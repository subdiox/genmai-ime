// The automatic update check of the IME (not part of Mozc).
//
// While the input method runs, it looks up the newest release once a day (`GenmaiUpdateSettings.isCheckDue`; the
// time of the last check is shared with the settings, so a check there counts too) if "Check for updates
// automatically" is on. A release newer than the running version that the user did not skip is announced with a
// notification once per version; clicking it opens the update dialog of the Genmai app. Nothing is downloaded
// without the user.

import AppKit
import GenmaiClient
import UserNotifications

@MainActor
public final class GenmaiUpdateChecker: NSObject, UNUserNotificationCenterDelegate {
  /// The first check waits so that it does not compete with loading the engine.
  static let initialDelay: Duration = .seconds(60)
  /// How often the IME looks whether a check is due.
  static let pollInterval: Duration = .seconds(60 * 60)

  private let launcher: MacAppLauncher
  private var task: Task<Void, Never>?
  /// The version last announced by this process.
  private var notifiedVersion: String?

  public init(launcher: MacAppLauncher = MacAppLauncher()) {
    self.launcher = launcher
  }

  public func start() {
    guard task == nil else { return }
    UNUserNotificationCenter.current().delegate = self
    task = Task { [weak self] in
      try? await Task.sleep(for: Self.initialDelay)
      while !Task.isCancelled {
        await self?.checkIfDue()
        try? await Task.sleep(for: Self.pollInterval)
      }
    }
  }

  func checkIfDue() async {
    let settings = GenmaiUpdateSettings.load()
    guard settings.isCheckDue() else { return }
    do {
      try await launcher.checkForUpdates()
    } catch {
      NSLog("Genmai: cannot launch update check: %@", error.localizedDescription)
      return
    }
    let result = GenmaiUpdateSettings.load()
    guard result.automaticCheck, result.lastCheck != settings.lastCheck,
      let version = result.availableVersion, version != result.skippedVersion, version != notifiedVersion,
      GenmaiModelRelease.compareVersions(version, GenmaiAppRelease.currentVersion) == .orderedDescending
    else { return }
    notifiedVersion = version
    await notify(version)
  }

  private func notify(_ version: String) async {
    let center = UNUserNotificationCenter.current()
    guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else {
      NSLog("Genmai: notifications are not allowed; update %@ is available", version)
      return
    }
    let content = UNMutableNotificationContent()
    let japanese = Locale.preferredLanguages.first?.hasPrefix("ja") ?? false
    content.title = japanese ? "Genmai \(version) が利用可能です" : "Genmai \(version) is available"
    content.body = japanese ? "クリックしてアップデートします。" : "Click to update."
    do {
      try await center.add(
        UNNotificationRequest(identifier: "update-\(version)", content: content, trigger: nil))
    } catch {
      NSLog("Genmai: cannot post the update notification: %@", "\(error)")
    }
  }

  public nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    await MainActor.run {
      _ = launcher.openApp(mode: AppScreen.updateDialog.rawValue, extraArg: "", environment: [:])
    }
  }

  /// Shown even while the IME is "active" (it is always in the background).
  public nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list]
  }
}
