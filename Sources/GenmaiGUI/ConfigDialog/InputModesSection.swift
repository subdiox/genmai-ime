#if os(macOS)
  import AppKit
  import GenmaiClient
  import SwiftUI

  struct InputModesSection: View {
    @State private var model = InputModesModel()

    var body: some View {
      Section {
        if let state = model.state, state.parentEnabled {
          ForEach(GenmaiInputMode.allCases) { mode in
            Toggle(isOn: model.binding(for: mode)) {
              Text(verbatim: mode.title)
              if model.pending == mode {
                ProgressView().controlSize(.small)
              }
            }
            .disabled(model.pending != nil || !state.canToggle(mode))
          }
          if model.failed {
            Label(
              settingsText("macOS did not apply the change. Check Input Sources in System Settings."),
              systemImage: "exclamationmark.triangle")
          }
        } else {
          Text(settingsText("Add Genmai under System Settings → Keyboard → Input Sources → Japanese."))
        }
      } header: {
        ConfigSectionHeader(title: "Input modes")
      } footer: {
        Text(settingsText("Choose which modes appear in the input menu. Keep at least one mode on."))
      }
      .onAppear(perform: model.refresh)
      .onReceive(DistributedNotificationCenter.default().publisher(for: SystemInputModes.changed)) { _ in
        model.refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        model.refresh()
      }
    }
  }

  extension GenmaiInputMode {
    fileprivate var title: String {
      switch self {
      case .hiragana: settingsText("Hiragana")
      case .katakana: settingsText("Katakana")
      case .halfKana: settingsText("Half-width Katakana")
      case .fullRoman: settingsText("Full-width Alphanumeric")
      case .roman: settingsText("Alphanumeric")
      }
    }
  }
#endif
