// Homebrew launches the settings helper with --cli so the IME itself never needs network access.
import Foundation
import GenmaiBase
import GenmaiClient
import GenmaiGUI
import Synchronization

@MainActor
enum GenmaiCLI {
  static func run(_ arguments: [String]) -> Never {
    let japanese = GUILanguage.current == .japanese
    let help =
      japanese
      ? "genmai model install    AI モデルをダウンロードし、準備完了後に AI 変換をオンにします。"
      : "genmai model install    Download the model and turn on AI conversion when it is ready."
    switch arguments {
    case [], ["-h"], ["--help"], ["model", "--help"]:
      print(help)
      exit(0)
    case ["model", "install"]:
      break
    default:
      fail(help, status: EX_USAGE)
    }
    guard RunLevel.isValidClientRunLevel() else {
      fail(japanese ? "sudo を付けずに実行してください。" : "Run this command without sudo.", status: EX_NOPERM)
    }

    // Let the installer roll back an interrupted replacement, including while the IME prepares Core ML.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let task = Task {
      let model = WelcomeModel(client: AppClient.shared)
      print(WelcomeStrings.text(.checking))
      let last = Mutex<Int64>(-1)
      do {
        try await model.installAndEnableAI { phase in
          switch phase {
          case .downloading(let received, let total):
            let step = received * 10 / max(total, 1)
            let changed = last.withLock { previous in
              defer { previous = step }
              return previous != step
            }
            if changed { print(WelcomeStrings.text(.downloading), "\(step * 10)%") }
          case .verifying:
            print(japanese ? "ファイルを検証中…" : "Verifying files…")
          case .installing:
            print(WelcomeStrings.text(.installing))
          case .preparing:
            print(WelcomeStrings.text(.preparing))
          }
        }
        print(WelcomeStrings.text(.enabled))
        exit(0)
      } catch is CancellationError {
        fail(japanese ? "インストールを中止しました。" : "Installation cancelled.", status: 130)
      } catch {
        fail(String(format: WelcomeStrings.text(.failed), String(describing: error)), status: 1)
      }
    }
    interrupt.setEventHandler { task.cancel() }
    interrupt.resume()
    withExtendedLifetime(interrupt) { dispatchMain() }
  }

  private static func fail(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
  }
}
