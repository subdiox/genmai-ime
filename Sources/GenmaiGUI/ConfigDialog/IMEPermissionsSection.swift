#if os(macOS)
  import SwiftUI

  struct IMEPermissionsSection: View {
    @State private var permissions: IMEPermissions?
    @State private var revision = 0

    var body: some View {
      Section {
        switch permissions {
        case nil:
          ProgressView(settingsText("Checking signature and permissions…"))
        case .unavailable:
          Label(settingsText("Could not verify input method permissions."), systemImage: "questionmark.circle")
        case .invalidSignature:
          Label(settingsText("The input method signature failed validation."), systemImage: "exclamationmark.triangle")
        case .unsandboxed:
          Label(
            settingsText("App Sandbox is off. Network access is unrestricted by App Sandbox."),
            systemImage: "exclamationmark.triangle")
        case .sandboxed(let client, let server):
          Label(settingsText("Signature verified · App Sandbox enabled"), systemImage: "checkmark.shield")
          LabeledContent(settingsText("Outgoing connections"), value: settingsText(client ? "Allowed" : "Blocked"))
          LabeledContent(settingsText("Incoming connections"), value: settingsText(server ? "Allowed" : "Blocked"))
        }
        Button(settingsText("Check again"), action: refresh)
          .disabled(permissions == nil)
      } header: {
        Text(settingsText("Input method network permissions"))
      } footer: {
        Text(
          settingsText(
            "Checks the input method on disk. The separate settings app downloads AI models and checks for app updates."
          ))
      }
      .task(id: revision) {
        let url = GenmaiPackageInstaller.inputMethodBundle
        let result = await Task.detached(priority: .utility) { IMEPermissions.inspect(url) }.value
        if !Task.isCancelled { permissions = result }
      }
    }

    private func refresh() {
      permissions = nil
      revision += 1
    }
  }
#endif
