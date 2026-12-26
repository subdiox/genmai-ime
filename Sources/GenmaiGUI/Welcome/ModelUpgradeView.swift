#if os(macOS)
  import GenmaiClient
  import SwiftUI

  public struct ModelUpgradeView: View {
    @State private var model: WelcomeModel
    @Environment(\.closeDialog) private var closeDialog

    public init(client: any GenmaiClientProtocol) {
      _model = State(initialValue: WelcomeModel(client: client))
    }

    private var downloadTitle: String {
      if case .failed = model.aiState { return AIStrings.text(.retry) }
      return AIStrings.text(.download)
    }

    public var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        if model.aiState == .enabled {
          Label(WelcomeStrings.text(.enabled), systemImage: "checkmark.circle.fill")
            .font(.title2.bold())
        } else {
          Label(WelcomeStrings.text(.upgradeTitle), systemImage: "arrow.down.circle")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
          WelcomeAISection(model: model, detail: .upgradeDetail)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Spacer()
          if model.aiState == .enabled {
            Button(WelcomeStrings.text(.done)) { closeDialog() }
              .keyboardShortcut(.defaultAction)
          } else if model.aiState.isBusy {
            Button(AIStrings.text(.cancel)) { model.cancel() }
              .keyboardShortcut(.cancelAction)
          } else {
            Button(WelcomeStrings.text(.later)) { closeDialog() }
              .keyboardShortcut(.cancelAction)
            Button(downloadTitle) { model.enableAI() }
              .keyboardShortcut(.defaultAction)
          }
        }
      }
      .padding(24)
      .frame(width: 440)
      .onAppear {
        AIModelUpgrade.markShown()
        GenmaiWelcome.markShown()
      }
    }
  }
#endif
