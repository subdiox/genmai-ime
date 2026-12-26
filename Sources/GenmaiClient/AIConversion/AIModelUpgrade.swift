import Foundation

/// One invitation per profile for the change in model format in Genmai 2.0.
public enum AIModelUpgrade {
  private static func marker(_ settingsURL: URL) -> URL {
    settingsURL.deletingLastPathComponent().appending(path: "ai_model_upgrade_2_shown")
  }

  public static func shouldOffer(settingsURL: URL = AIConversionSettings.fileURL) -> Bool {
    let files = FileManager.default
    guard !files.fileExists(atPath: marker(settingsURL).path) else { return false }
    let settings = AIConversionSettings.load(from: settingsURL)
    guard settings.enabled else { return false }
    let directory = settings.resolvedModelDirectory
    guard !AIModelStatus.check(directory).isFound else { return false }
    // Recognize actual old installations, including local exports without a release tag.
    // A missing or incomplete download alone is not evidence of a previous installation.
    func has(_ name: String) -> Bool { files.fileExists(atPath: directory.appending(path: name).path) }
    guard has("config.json"), has(AIModelInstaller.coreMLConfigFileName) else { return false }
    let legacy = AIModelInstaller.legacyFiles(in: directory)
    let oldProgram = legacy.contains { $0.hasSuffix(".mlmodelc") || $0.hasSuffix(".mlpackage") }
    return (oldProgram && (has("tokenizer.json") || has("lex.bin")))
      || (has("reader.mlmodelc") && has("decoder.mlmodelc") && has("vocab.txt") && has("relwords.json"))
  }

  /// Only the window records presentation. A failed launch must not consume the invitation.
  public static func markShown(settingsURL: URL = AIConversionSettings.fileURL) {
    do {
      try Data().write(to: marker(settingsURL), options: .atomic)
    } catch {
      NSLog("Genmai: could not save the model upgrade notice state: %@", error.localizedDescription)
    }
  }
}
