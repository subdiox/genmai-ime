#if os(macOS)
  import AppKit
  import SwiftUI

  /// Show the exact command to run in Terminal. Copying never starts a shell or asks for authorization.
  struct HomebrewCommandView: View {
    enum Action: String {
      case upgrade = "brew upgrade --cask genmai"
      case uninstall = "brew uninstall --cask genmai"

      var instruction: String {
        switch self {
        case .upgrade:
          settingsText("Run this command in Terminal to update [ProductName], then log out of macOS and log back in.")
        case .uninstall:
          settingsText("Run this command in Terminal to remove [ProductName], then log out of macOS and log back in.")
        }
      }

      @MainActor
      func copy(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(rawValue, forType: .string)
      }
    }

    let action: Action
    @State private var copied: Bool?

    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        Text(verbatim: action.instruction)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
          Text(verbatim: action.rawValue)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
          Spacer(minLength: 0)
          Button {
            copied = action.copy(to: .general)
          } label: {
            Label(buttonTitle, systemImage: copied == true ? "checkmark" : "doc.on.doc")
          }
          .accessibilityValue(action.rawValue)
          .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
          }
        }
      }
    }

    private var buttonTitle: String {
      switch copied {
      case true: settingsText("Copied")
      case false: settingsText("Copy failed")
      case nil: settingsText("Copy")
      }
    }
  }
#endif
