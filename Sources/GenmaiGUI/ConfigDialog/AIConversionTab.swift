// The "AI" tab of the config dialog (not part of Mozc): AI conversion with the local genmai model.
// Settings live in ai_conversion.json (AIConversionSettings), not in the Mozc Config proto.

import Foundation
import GenmaiClient
import SwiftUI

/// English / Japanese strings of the AI tab (Mozc's Qt translations do not have them).
public enum AIStrings {
  public enum Key: CaseIterable, Sendable {
    case tab, sectionAI, enable, explanation, downloadToEnable, settingUp, sectionSettings, timeout, candidates,
      draftBeams,
      sectionModel,
      modelInstalled,
      modelInstalledUnknown, modelNotInstalled,
      modelUpToDate, download, update, downloadNote, downloading, verifying, installing, cancel, installFailed,
      remove, removeConfirm, removeFailed, checkingLatest, latestFailed, retry,
      checkAgain, saveFailed, milliseconds, preparing, rowInstalled, rowNotInstalled
  }

  static let english: [Key: String] = [
    .tab: "AI",
    .sectionAI: "AI conversion",
    .enable: "Use AI conversion",
    .downloadToEnable: "Download the model below to enable AI conversion. Initial setup can take 60 seconds or longer.",
    .settingUp:
      "Only dictionary conversion is available during setup. AI conversion will turn on automatically when setup finishes.",
    .explanation:
      "Converts with a local language model (genmai) in addition to the dictionary-based conversion and puts its result first when it differs. Your input is never sent over the network. Turned off, only the dictionary-based conversion is used.",
    .sectionSettings: "Settings",
    .timeout: "Maximum wait at the conversion key",
    .candidates: "Number of AI candidates",
    .draftBeams: "Beam width while typing (lower is faster)",
    .sectionModel: "Model",
    .modelInstalled: "Version %@ is installed.",
    .modelInstalledUnknown: "A model is installed (version unknown).",
    .modelNotInstalled: "No model is installed.",
    .modelUpToDate: "Version %@ is up to date.",
    .download: "Download",
    .update: "Update",
    .downloadNote: "Downloads the model from Hugging Face. Your input stays on this device.",
    .downloading: "Downloading…",
    .verifying: "Verifying the download…",
    .installing: "Installing…",
    .preparing: "Preparing the model for the Neural Engine… This can take 60 seconds or longer.",
    .cancel: "Cancel",
    .installFailed: "Could not install the model: %@",
    .checkingLatest: "Checking for the latest model…",
    .latestFailed: "Could not check for the latest model: %@",
    .retry: "Retry",
    .remove: "Remove…",
    .removeConfirm: "Remove the AI model? AI conversion will be unavailable until you download it again.",
    .rowInstalled: "Version %@ installed",
    .rowNotInstalled: "Not installed",
    .removeFailed: "Could not remove the model: %@",
    .checkAgain: "Check again",
    .saveFailed: "Failed to save the AI conversion settings.",
    .milliseconds: "%d ms",
  ]

  static let japanese: [Key: String] = [
    .tab: "AI",
    .sectionAI: "AI 変換",
    .enable: "AI 変換を使う",
    .downloadToEnable: "下の「ダウンロード」で AI 変換を有効にできます。初回の準備には 60 秒以上かかることがあります。",
    .settingUp: "準備中は辞書変換のみ使えます。準備がすべて完了すると、AI 変換が自動でオンになります。",
    .explanation:
      "辞書を用いた変換に加えてローカルの言語モデル (genmai) で変換し、結果が異なる場合はそれを第一候補にします。入力内容がネットワークに送信されることはありません。オフにすると辞書を用いた変換だけを使います。",
    .sectionSettings: "設定",
    .timeout: "変換キーでの最大待ち時間",
    .candidates: "AI 候補の数",
    .draftBeams: "入力中の探索幅（小さいほど速度優先）",
    .sectionModel: "モデル",
    .modelInstalled: "バージョン %@ がインストールされています。",
    .modelInstalledUnknown: "モデルがインストールされています（バージョン不明）。",
    .modelNotInstalled: "モデルがインストールされていません。",
    .modelUpToDate: "バージョン %@ は最新版です。",
    .download: "ダウンロード",
    .update: "アップデート",
    .downloadNote: "Hugging Face からモデルをダウンロードします。入力内容は送信されません。",
    .downloading: "ダウンロード中…",
    .verifying: "ダウンロードを検証中…",
    .installing: "インストール中…",
    .preparing: "Neural Engine 用にモデルを準備中… 60 秒以上かかることがあります。",
    .cancel: "キャンセル",
    .installFailed: "モデルをインストールできませんでした: %@",
    .checkingLatest: "最新のモデルを確認中…",
    .latestFailed: "最新のモデルを確認できませんでした: %@",
    .retry: "再試行",
    .remove: "削除…",
    .removeConfirm: "AI モデルを削除しますか？ 再ダウンロードするまで AI 変換は使えません。",
    .rowInstalled: "バージョン %@ をインストール済み",
    .rowNotInstalled: "インストールされていません",
    .removeFailed: "モデルを削除できませんでした: %@",
    .checkAgain: "再確認",
    .saveFailed: "AI 変換の設定を保存できませんでした。",
    .milliseconds: "%d ミリ秒",
  ]

  public static func text(_ key: Key, language: GUILanguage = .current) -> String {
    let table = language == .japanese ? japanese : english
    return GUIUtil.replaceString(table[key] ?? english[key] ?? "")
  }

  /// The model status line: which model and release is installed (the folder is managed by the installer and not
  /// shown).
  public static func modelStatus(_ status: AIModelStatus, language: GUILanguage = .current) -> String {
    switch status {
    case .found(_, let info?):
      return String(format: text(.modelInstalled, language: language), info.version)
    case .found(_, nil):
      return text(.modelInstalledUnknown, language: language)
    case .missing:
      return text(.modelNotInstalled, language: language)
    }
  }

  /// A button title (`.download` / `.update`) or status line (`.modelUpToDate`) about `release`.
  public static func releaseText(_ key: Key, _ release: GenmaiModelRelease, language: GUILanguage = .current)
    -> String
  {
    let label = text(key, language: language)
    return key == .modelUpToDate ? String(format: label, release.info.version) : label
  }

  /// What the running installation is doing.
  public static func installPhase(_ phase: AIModelInstaller.Phase, language: GUILanguage = .current) -> String {
    switch phase {
    case .downloading:
      return text(.downloading, language: language)
    case .verifying:
      return text(.verifying, language: language)
    case .installing:
      return text(.installing, language: language)
    case .preparing:
      return text(.preparing, language: language)
    }
  }

  public static func rowStatus(_ status: AIModelStatus, language: GUILanguage = .current)
    -> String
  {
    guard status.isFound else { return text(.rowNotInstalled, language: language) }
    guard case .found(_, let info?) = status else { return text(.modelInstalledUnknown, language: language) }
    return String(format: text(.rowInstalled, language: language), info.version)
  }

  /// The explanation under the download button.
  public static func downloadNote(_ release: GenmaiModelRelease, language: GUILanguage = .current) -> String {
    text(.downloadNote, language: language)
  }
}

extension ConfigDialogModel {
  static let aiTimeoutItems: [Int] = [0, 15, 30, 50, 100, 200, 300, 500, 1000, 2000]

  static var aiTimeoutPickerItems: [(Int, String)] {
    aiTimeoutItems.map { ($0, String(format: AIStrings.text(.milliseconds), $0)) }
  }

  static var aiCandidatePickerItems: [(Int, String)] {
    AIConversionSettings.candidateCountRange.map { ($0, "\($0)") }
  }

}

#if os(macOS)
  struct AIConversionTab: View {
    @Bindable var model: ConfigDialogModel

    var body: some View {
      Form {
        SettingsPaneHeader(pane: .ai)
        Section {
          ConfigToggle(label: AIStrings.text(.enable), isOn: $model.aiConversionEnabled)
            .disabled(!model.aiModelStatus().isFound)
          Text(verbatim: AIStrings.text(model.aiExplanation))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } header: {
          Text(verbatim: AIStrings.text(.sectionAI))
        }
        Section {
          ConfigPicker(
            label: AIStrings.text(.timeout), selection: $model.aiValues.timeoutMilliseconds,
            items: ConfigDialogModel.aiTimeoutPickerItems)
          ConfigPicker(
            label: AIStrings.text(.draftBeams), selection: $model.aiValues.draftBeams,
            items: AIConversionSettings.draftBeamRange.map { ($0, "\($0)") })
          ConfigPicker(
            label: AIStrings.text(.candidates), selection: $model.aiValues.candidateCount,
            items: ConfigDialogModel.aiCandidatePickerItems)
        } header: {
          Text(verbatim: AIStrings.text(.sectionSettings))
        }
        .disabled(!model.aiConversionEnabled)
        Section {
          AIModelRow(model: model, size: .default)
        } header: {
          HStack {
            Text(verbatim: AIStrings.text(.sectionModel))
            Spacer()
            Button(AIStrings.text(.checkAgain)) {
              model.refreshAIModelStatus()
              Task { await model.checkLatestAIModels(force: true) }
            }
            .font(.callout)
            .disabled(model.aiModelInstall.isRunning)
          }
        }
      }
      .formStyle(.grouped)
      .task {
        model.refreshAIModelStatus()
        await model.checkLatestAIModels()
      }
    }
  }

  /// Installed version, download / update with progress and
  /// its removal.
  struct AIModelRow: View {
    let model: ConfigDialogModel
    let size: AIModelSize

    var body: some View {
      let status = model.aiModelStatus(size)
      let installing = model.aiModelInstallSize == size && model.aiModelInstall.isRunning
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Image(systemName: status.isFound ? "checkmark.circle.fill" : "circle.dashed")
            .foregroundStyle(status.isFound ? .green : .secondary)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: AIStrings.rowStatus(status))
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          Spacer()
          if status.isFound, !installing {
            Button(AIStrings.text(.remove), role: .destructive) { model.removeAIModel(size) }
              .disabled(model.aiModelInstall.isRunning)
          }
        }
        if installing, case .running(let phase) = model.aiModelInstall {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: AIStrings.installPhase(phase))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
              if case .downloading(let received, let total) = phase {
                ProgressView(value: Double(received), total: Double(max(total, 1)))
              } else {
                ProgressView()
                  .progressViewStyle(.linear)
              }
            }
            if phase != .preparing {
              Button(AIStrings.text(.cancel)) { model.cancelAIModelInstall() }
            }
          }
        } else {
          AIModelLatestRow(model: model, size: size)
          if model.aiModelInstallSize == size, case .failed(let message) = model.aiModelInstall {
            Text(verbatim: String(format: AIStrings.text(.installFailed), message))
              .font(.callout)
              .foregroundStyle(.red)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  /// What the newest release of a model is and whether to download it.
  struct AIModelLatestRow: View {
    let model: ConfigDialogModel
    let size: AIModelSize

    var body: some View {
      let status = model.aiModelStatus(size)
      switch model.aiModelLatest[size] ?? .unknown {
      case .unknown, .checking:
        HStack(spacing: 8) {
          ProgressView()
            .controlSize(.small)
          Text(verbatim: AIStrings.text(.checkingLatest))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      case .failed(let message):
        HStack(alignment: .firstTextBaseline) {
          Text(verbatim: String(format: AIStrings.text(.latestFailed), message))
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button(AIStrings.text(.retry)) {
            Task { await model.checkLatestAIModel(size, force: true) }
          }
        }
      case .available(let release):
        if status.needsInstall(release) {
          VStack(alignment: .leading, spacing: 6) {
            Button(AIStrings.releaseText(status.isFound ? .update : .download, release)) {
              model.installAIModel(size)
            }
            .disabled(model.aiModelInstall.isRunning)
            Text(verbatim: AIStrings.downloadNote(release))
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        } else {
          Text(verbatim: AIStrings.releaseText(.modelUpToDate, release))
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
    }
  }
#endif
