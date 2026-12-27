// The AI conversion hook (not part of Mozc).
//
// GenmaiCore and GenmaiSession stay pure Mozc. The hook is attached from the outside, at two points:
// 1. `AugmentedEngine` wraps the Mozc `Engine` (`EngineInterface`) that `SessionHandler` is created with, and
//    gives every session an `EngineConverter` over an `AugmentingConverter`, a forwarding decorator of Mozc's
//    `ConverterInterface`. `startConversion` (the conversion key) is augmented: after Mozc converted, the AI result
//    (if ready) is merged into Mozc's segments (`AIConversionMerger`). Suggestion / prediction
//    (`startPrediction`, `startPredictionWithPreviousSuggestion`) gets the ready AI conversion of the whole
//    composition as its first candidate (`augmentSuggestion`). Everything else (resize, focus, commit, learning)
//    goes to Mozc unchanged.
// 2. `SessionHandlerBackend.evalCommand` reports every command to the hook (`willEvaluate` / `didEvaluate`): the
//    hook tracks the active session, its left context (IMK surrounding text + the text committed in the
//    session), and starts background pre-conversion of the composition after each keystroke.
// With AI conversion disabled, both points only forward: the IME behaves exactly like Mozc.
//
// Threading: Mozc's evalCommand is synchronous on the main actor and never waits for the model: the model work
// runs on the cooperative pool (the augmenter's actors, speculatively after every keystroke), and the
// conversion key only uses a result that is already there (`ConversionAugmenter.readyResult`). Waiting for a
// result that is still being computed happens *before* the key is evaluated, asynchronously:
// `conversionWait(for:)` returns a task (bounded by the timeout) that the caller awaits before sending the
// conversion key (the input controller queues the key and the keys after it meanwhile; `sendKey(_:via:)` does it
// for in-process clients such as the evaluation and tests). No thread is ever blocked.
//
// The speculative AI conversion of a keystroke usually finishes after Mozc answered that keystroke. To show it in
// the suggestion window anyway, `suggestionUpdate()` returns a task that finishes when the result for the active
// composition arrives; the input controller then re-requests the suggestion for the unchanged composition
// (MOVE_CURSOR to the current cursor position) and updates only the candidate window.

import Foundation
import GenmaiBase
import GenmaiCore
import GenmaiProtocol
import Synchronization

public final class AIConversionHook: Sendable {
  /// Limit only committed left context. The active composition is passed separately in full.
  public static let maxContextLength = 64

  public let augmenter: any ConversionAugmenter
  /// Safety limit for a stalled model, independent of the user profile.
  public static let stallLimitMilliseconds = 5000
  private let stallLimit: Duration

  /// What happened at the last conversion key (diagnostics, self test, evaluation).
  public struct ConversionRecord: Sendable, Equatable {
    public var reading: String
    public var context: String
    public var texts: [String]
    /// Time spent waiting for the AI result before the conversion key was evaluated (`conversionWait`).
    public var waited: Duration
    /// The AI result was not ready at the conversion key (not awaited, or not finished within the timeout).
    public var timedOut: Bool
    public var error: String?
    public var outcome: AIConversionMerger.Outcome
    /// AI candidates dropped by the reading check.
    public var unreadable: [String] = []
  }

  struct SessionState {
    /// Text before the cursor reported by the application (IMK surrounding text), when available.
    var surrounding = ""
    // An empty field or a completed undo overrides any stale converter history.
    var hasExplicitContext = false
    /// Text committed in this session since `surrounding` was taken (or since the field / context was reset).
    var committed = ""
    /// The last composition handed to `prepare`.
    var lastReading = ""
    var startedPrediction: (reading: String, context: String)?
    /// A suggestion was built before its result arrived. The cache can fill
    /// between prediction and the controller asking for the update task.
    var pendingSuggestion: (reading: String, context: String)?
  }

  // A single-use snapshot for the unchanged desktop suggestion. Only a
  // matching cursor refresh immediately after suggestionUpdate can reuse it.
  // A Segment is mutable. Keep a private deep copy, expose only a copy out.
  private struct FrozenSegment: @unchecked Sendable {
    private let copy: Segment
    init(_ source: Segment) { copy = source.copy() }
    func restore(into target: Segment) { target.assign(from: copy) }
  }
  // Start only when a client requests an asynchronous update. Each job
  // owns its history and publishes a single, completed dictionary pass.
  private final class Preparation: Sendable {
    private let result = Mutex<Segments?>(nil)
    private let history: [FrozenSegment]
    private let dictionary: any ImmutableConverterInterface
    private let key: String
    private let options: ConversionRequest.Options

    init(_ converter: Converter, _ request: ConversionRequest, _ segments: Segments) {
      history = segments.historySegments.map(FrozenSegment.init)
      dictionary = converter.immutableConverter
      key = request.key()
      options = request.options()
    }

    func run() {
      result.withLock { slot in
        let copy = Segments()
        for segment in history { segment.restore(into: copy.addSegment()) }
        copy.initForConvert(key)
        _ = dictionary.convert(options, copy)
        slot = copy
      }
    }

    func take() -> sending Segments? {
      result.withLockIfAvailable { value -> sending Segments? in
        let output = value
        value = nil
        return output
      } ?? nil
    }
  }

  private struct Prediction {
    let session: UInt64
    let key, reading, context: String
    let cursor: Int
    let segment: FrozenSegment
    let preparation: Preparation?
    var job: Task<Void, Never>?
    var requested = false
    var refreshing = false
  }
  private let prediction = Mutex<Prediction?>(nil)

  struct State {
    var settings = AIConversionSettings()
    var sessions: [UInt64: SessionState] = [:]
    var activeSession: UInt64 = 0
    var pendingSurrounding: String?
    var lastConversion: ConversionRecord?
    /// The last wait started by `conversionWait`.
    var lastWait: WaitRecord?
  }

  struct WaitRecord {
    var reading: String
    var context: String
    var waited: Duration = .zero
    var error: String?
  }

  private let state = Mutex(State())

  /// The opt-in debug log (`debug_log` in the settings).
  public let debugLog: AIConversionDebugLog

  private enum Personalization {
    case normal, dictionaryOnly, none

    init(_ config: Config, incognito: Bool) {
      if incognito || config.incognitoMode {
        self = .none
      } else if config.historyLearningLevel == .noHistory || !config.useHistorySuggest {
        self = .dictionaryOnly
      } else {
        self = .normal
      }
    }
  }

  private struct ReadingCheckState {
    var access = Personalization.normal
    /// The engine's data set (set by `AugmentedEngine`).
    var dataManager: DataManager?
    /// The engine's user dictionary and prediction history (their words are proposed to the AI conversion).
    var userDictionary: (any DictionaryInterface)?
    var history: UserHistoryStorage?
    var learnedWords: AILearnedWords?
    var checker: AIReadingChecker?
    var scorer: AIDictionaryScorer?
    var posMatcher: PosMatcher?
    var task: AIDictionaryLoad?
  }

  /// The reading check of AI candidates and the dictionary that supplies the model candidates, built in the background from
  /// the engine's data set once AI conversion is enabled. The ranker waits for this task.
  private let readingCheck = Mutex(ReadingCheckState())

  public init(
    augmenter: any ConversionAugmenter, settings: AIConversionSettings = AIConversionSettings(),
    debugLog: AIConversionDebugLog = AIConversionDebugLog(),
    stallLimit: Duration = .milliseconds(AIConversionHook.stallLimitMilliseconds)
  ) {
    self.augmenter = augmenter
    self.debugLog = debugLog
    self.stallLimit = stallLimit
    apply(settings)
  }

  // MARK: - Settings

  public var settings: AIConversionSettings { state.withLock { $0.settings } }

  public var isEnabled: Bool { settings.enabled }

  public func apply(_ settings: AIConversionSettings) {
    prediction.withLock {
      $0?.job?.cancel()
      $0 = nil
    }
    let s = settings.sanitized
    state.withLock { $0.settings = s }
    debugLog.configure(enabled: s.enabled && s.debugLog)
    augmenter.configure(s)
    startReadingCheckIfNeeded()
  }

  // MARK: - Reading check

  /// The data set whose system dictionary the reading check uses, and the user dictionary whose words the
  /// dictionary proposes (called by `AugmentedEngine`).
  func attachReadingCheckData(
    _ dataManager: DataManager, userDictionary: (any DictionaryInterface)? = nil, history: UserHistoryStorage? = nil
  ) {
    readingCheck.withLock {
      $0.access = Personalization(ConfigHandler.getCopiedConfig(), incognito: false)
      $0.dataManager = dataManager
      $0.userDictionary = userDictionary
      $0.history = history
    }
    startReadingCheckIfNeeded()
  }

  /// A commit was learned (Mozc's predictor adds it to the history in `finishConversion`): the learned words are
  /// copied again, so that a word converted now is proposed from the next conversion on.
  func didFinishConversion() {
    if let learned = readingCheck.withLock({ $0.learnedWords }) {
      learned.invalidate()
      augmenter.invalidateDictionaryResults()
    }
  }

  /// The user dictionary or the history may have changed (engine reload, history cleared): the learned words are
  /// copied again and costs computed again.
  func dictionaryChanged() {
    prediction.withLock {
      $0?.job?.cancel()
      $0 = nil
    }
    let (scorer, learned) = readingCheck.withLock { ($0.scorer, $0.learnedWords) }
    learned?.invalidate()
    scorer?.clearCache()
    augmenter.invalidateDictionaryResults()
  }

  // A model cache belongs to a single set of permitted dictionaries. Switching
  // modes drops pending results before any new input is sent to the model.
  func updateAccess(_ config: Config, incognito: Bool = false) {
    let access = Personalization(config, incognito: incognito)
    let changed = readingCheck.withLock { r in
      guard r.access != access else { return false }
      r.access = access
      r.task?.cancel()
      r.task = nil
      r.scorer = nil
      r.learnedWords = nil
      return true
    }
    guard changed else { return }
    prediction.withLock {
      $0?.job?.cancel()
      $0 = nil
    }
    state.withLock { s in
      s.sessions.removeAll()
      s.pendingSurrounding = nil
      s.lastWait = nil
      s.lastConversion = nil
    }
    startReadingCheckIfNeeded()
  }

  private func startReadingCheckIfNeeded() {
    let s = settings
    guard s.enabled else { return }
    readingCheck.withLock { r in
      guard r.task == nil, let dataManager = r.dataManager else { return }
      let userDictionary = r.access == .none ? nil : r.userDictionary
      let previousChecker = r.checker
      let learnedWords = (r.access == .normal ? r.history : nil).map {
        AILearnedWords(storage: $0, posID: PosMatcher(dataManager.getPosMatcherData()).getGeneralNounId())
      }
      r.learnedWords = learnedWords
      r.task = Task.detached { [weak self] in
        var checker: AIReadingChecker?
        var scorer: AIDictionaryScorer?
        do {
          checker = try previousChecker ?? AIReadingChecker(dataManager: dataManager)
          scorer = try AIDictionaryScorer(
            dataManager: dataManager, userDictionary: userDictionary, learnedWords: learnedWords)
        } catch {
          GenmaiLog.error("AI reading check unavailable: \(error)")
        }
        guard let self else { return nil }
        self.readingCheck.withLock {
          guard !Task.isCancelled else { return }
          $0.checker = checker
          $0.scorer = scorer
          $0.posMatcher = PosMatcher(dataManager.getPosMatcherData())
        }
        return scorer
      }
      // Queue the dictionary before the first keystroke, even while it is being built.
      augmenter.setDictionary(r.task)
    }
  }

  /// Waits until the reading check is built (evaluation, tests); returns at once if it is not being built.
  public func waitForReadingCheck() async {
    _ = await readingCheck.withLock { $0.task }?.value
  }

  // Mozc has already filtered its own candidates. Check newly generated
  // sentences and individual pieces, including alternatives after alignment.
  private func candidateRule(_ request: ConversionRequest) -> (String, String) -> Bool {
    let dictionary = readingCheck.withLock { $0.userDictionary as? any UserDictionaryInterface }
    let suppression = dictionary?.hasSuppressedEntries() == true ? dictionary : nil
    let allowEnglish = request.options().useT13nConversion
    if suppression == nil && allowEnglish { return { _, _ in true } }
    return { key, text in
      if suppression?.isSuppressedEntry(key, text) == true { return false }
      if !allowEnglish, !key.unicodeScalars.contains(where: Self.isRomajiLetter),
        Util.isEnglishTransliteration(Japanese.fullWidthAsciiToHalfWidthAscii(text)),
        text.unicodeScalars.contains(where: Self.isRomajiLetter)
      {
        return false
      }
      return true
    }
  }

  /// The AI texts in the conversion character form, without empty and duplicate ones, and without those that do
  /// not read as `key` (the conversion key, hiragana) when the reading check is on. `dropped`: the texts the check
  /// removed.
  func candidateTexts(
    _ raw: [String], key: String, settings: AIConversionSettings, allows: (String, String) -> Bool = { _, _ in true },
    firstOnly: Bool = false
  ) -> (
    texts: [String], dropped: [String]
  ) {
    let forms = CharacterFormManager.getCharacterFormManager()
    var seen = Set<String>()
    let texts = raw.compactMap { text -> String? in
      guard !text.isEmpty, allows(key, text) else { return nil }
      let formatted = forms.convertConversionString(text)
      guard !formatted.isEmpty, seen.insert(formatted).inserted,
        formatted == text || allows(key, formatted)
      else { return nil }
      return formatted
    }
    guard settings.readingCheck, let checker = readingCheck.withLock({ $0.checker }) else {
      return (texts, [])
    }
    let kept = checker.filter(texts, reading: key, limit: firstOnly ? 1 : texts.count)
    if firstOnly { return (kept, []) }
    return (kept, texts.filter { !kept.contains($0) })
  }

  /// Mozc's text for a group of segments stays instead of the AI's when one of the segments' top is a proper noun
  /// (`PosMatcher.isUniqueNoun`) and the AI either wrote the segments' reading in kana where Mozc has kanji
  /// (莇平 → アザミヒラ) or differs only in kanji and the dictionary rates the AI's spelling at least
  /// `dictionaryWordMargin` worse (or cannot produce it): the model writes names it does not know in kana or invents
  /// spellings (日下部町 → 草壁町), Mozc's dictionary knows them. Off without the scorer.
  func dictionaryWordRule() -> (AIConversionMerger.Piece, String, [Candidate]) -> Bool {
    let (scorer, posMatcher) = readingCheck.withLock { ($0.scorer, $0.posMatcher) }
    guard let scorer, let posMatcher else { return { _, _, _ in false } }
    return { engine, ai, tops in
      guard tops.contains(where: { posMatcher.isUniqueNoun($0.lid) }) else { return false }
      if engine.value.contains(where: AIReadingChecker.isKanji), Japanese.katakanaToHiragana(ai) == engine.key {
        return true
      }
      guard AIDictionaryScorer.kanaSkeleton(engine.value) == AIDictionaryScorer.kanaSkeleton(ai),
        let engineCost = scorer.cost(engine.value, reading: engine.key)
      else { return false }
      guard let aiCost = scorer.cost(ai, reading: engine.key) else { return true }
      return aiCost - engineCost >= Self.dictionaryWordMargin
    }
  }

  /// See `dictionaryWordRule` (Mozc cost units: 500 = one nat).
  static let dictionaryWordMargin = 2000

  /// Re-reads `ai_conversion.json` (on the reload notification from GenmaiApp).
  public func reloadSettings() {
    apply(AIConversionSettings.load())
  }

  public var lastConversion: ConversionRecord? { state.withLock { $0.lastConversion } }

  // MARK: - Session tracking (called by SessionHandlerBackend around evalCommand, main actor)

  /// The text before the insertion point of the focused field (up to `maxContextLength` characters), read by
  /// the input controller at the start of a composition. Applies to the session of the next command.
  public func noteSurroundingText(_ text: String) {
    state.withLock { $0.pendingSurrounding = text }
  }

  public func willEvaluate(_ input: Input) {
    prediction.withLock { saved in
      if let p = saved, p.requested, !p.refreshing, input.type == .sendCommand,
        input.command.type == .moveCursor, input.id == p.session, Int(input.command.cursorPosition) == p.cursor
      {
        saved?.refreshing = true
      } else {
        saved?.job?.cancel()
        saved = nil
      }
    }
    switch input.type {
    case .sendKey, .testSendKey, .sendCommand:
      break
    default:
      // CREATE_SESSION (sent lazily right before the first key), server commands, ...
      return
    }
    state.withLock { s in
      s.activeSession = input.id
      var session = s.sessions[input.id] ?? SessionState()
      session.pendingSuggestion = nil
      session.startedPrediction = nil
      if input.type == .sendCommand && [.resetContext, .revert].contains(input.command.type) {
        session = SessionState(hasExplicitContext: true)
      }
      if let pending = s.pendingSurrounding {
        s.pendingSurrounding = nil
        session.hasExplicitContext = true
        session.surrounding = Self.suffix(pending)
        session.committed = ""
      } else if input.hasContext && input.context.hasPrecedingText {
        // Clients without the extended surrounding text (Mozc's own 20-character preceding_text).
        session.hasExplicitContext = true
        let preceding = input.context.precedingText
        let current = session.surrounding + session.committed
        if preceding.isEmpty {
          session = SessionState(hasExplicitContext: true, lastReading: session.lastReading)
        } else if !current.hasSuffix(preceding) {
          session.surrounding = Self.suffix(preceding)
          session.committed = ""
        }
      }
      s.sessions[input.id] = session
    }
  }

  func restoreSuggestion(_ request: ConversionRequest, _ segments: Segments, prepared: inout Segments?) -> Bool {
    guard request.requestType() == .suggestion, !request.options().incognitoMode,
      segments.conversionSegmentsSize == 0, isEnabled
    else { return false }
    let session = state.withLock { $0.activeSession }
    return prediction.withLock { saved in
      guard let p = saved, p.refreshing else { return false }
      saved = nil
      guard p.session == session, request.key() == p.key,
        request.composer().getCursor() == p.cursor,
        conversionContext(segments) == p.context,
        CharacterFormManager.getCharacterFormManager().convertPreeditString(
          request.composer().getQueryForConversion()) == p.reading
      else { return false }
      prepared = p.preparation?.take()
      p.segment.restore(into: segments.addSegment())
      return true
    }
  }

  // Mozc also runs internal, options-only incognito requests while the active
  // session still uses its personal dictionary. Never share a model result across those requests.
  private func matchesSession(_ request: ConversionRequest) -> Bool {
    !request.incognitoMode() || request.config().incognitoMode || request.request().isIncognitoMode
  }

  // Overlap AI with dictionary prediction. didEvaluate reconciles the final preedit and context.
  func beginSuggestion(_ request: ConversionRequest) {
    guard request.requestType() == .suggestion, matchesSession(request), augmenter.isReady, isEnabled else { return }
    let reading = CharacterFormManager.getCharacterFormManager().convertPreeditString(
      request.composer().getQueryForConversion())
    guard !reading.isEmpty, !reading.unicodeScalars.contains(where: Self.isRomajiLetter) else { return }
    let context: String? = state.withLock { s in
      guard var session = s.sessions[s.activeSession], reading != session.lastReading else { return nil }
      let context = Self.suffix(session.surrounding + session.committed)
      session.startedPrediction = (reading, context)
      s.sessions[s.activeSession] = session
      return context
    }
    if let context { augmenter.prepare(reading: reading, context: context) }
  }

  public func didEvaluate(_ input: Input, _ output: Output?) {
    let sessionID = input.type == .createSession ? (output?.id ?? input.id) : input.id
    if input.type == .deleteSession {
      _ = state.withLock { $0.sessions.removeValue(forKey: sessionID) }
      return
    }
    guard let output else { return }
    let prepareRequest: (String, String)? = state.withLock { s in
      var prepareRequest: (String, String)?
      var session = s.sessions[sessionID] ?? SessionState()
      if output.hasDeletionRange {
        // Undo refers to the old committed text, in Unicode scalars.
        let count = max(0, Int(output.deletionRange.length))
        session.hasExplicitContext = true
        let previous = session.surrounding + session.committed
        session.surrounding = ""
        session.committed =
          Int(output.deletionRange.offset) == -count
          ? String(previous.unicodeScalars.dropLast(count)) : ""
      }
      if output.hasResult && !output.result.value.isEmpty {
        session.committed = Self.suffix(session.committed + output.result.value)
      }
      let reading = Self.compositionReading(output)
      if reading.isEmpty {
        session.lastReading = ""
      } else if reading != session.lastReading || session.startedPrediction != nil {
        session.lastReading = reading
        let context = Self.suffix(session.surrounding + session.committed)
        if s.settings.enabled
          && (session.startedPrediction?.reading != reading || session.startedPrediction?.context != context)
        {
          prepareRequest = (reading, context)
        }
      }
      s.sessions[sessionID] = session
      return prepareRequest
    }
    if let (reading, context) = prepareRequest, augmenter.isReady {
      augmenter.prepare(reading: reading, context: context)
    }
  }

  /// The left context of `sessionID` (the active session by default).
  public func context(for sessionID: UInt64? = nil) -> String {
    state.withLock { s in
      let session = s.sessions[sessionID ?? s.activeSession] ?? SessionState()
      return Self.suffix(session.surrounding + session.committed)
    }
  }

  static func suffix(_ text: String) -> String {
    String(text.suffix(maxContextLength))
  }

  /// The hiragana of a composition (no conversion in progress), without the pending romaji at its end; "" while
  /// converting / predicting or when there is no preedit.
  static func isRomajiLetter(_ s: Unicode.Scalar) -> Bool {
    switch s.value {
    case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A: true
    default: false
    }
  }

  static func compositionReading(_ output: Output) -> String {
    guard output.hasPreedit, !output.preedit.segment.isEmpty,
      !output.preedit.segment.contains(where: { $0.annotation == .highlight })
    else {
      return ""
    }
    var text = output.preedit.segment.map(\.value).joined()
    // Romaji still being typed: pending Latin letters (full-width in the default preedit form: かいｓ).
    var pending = ""
    while let last = text.unicodeScalars.last, isRomajiLetter(last) {
      pending.unicodeScalars.insert(text.unicodeScalars.removeLast(), at: pending.unicodeScalars.startIndex)
    }
    // A pending "n" is converted as ん by the conversion key (Mozc's conversion query): speculate on that.
    if (pending == "n" || pending == "ｎ") && !text.isEmpty {
      text += "ん"
    }
    return text
  }

  // MARK: - Conversion (called by AugmentingConverter inside evalCommand)

  /// Waits for the AI conversion of the segments Mozc just made and merges it into them.
  func augmentConversion(_ request: ConversionRequest, _ segments: Segments, _ converter: any ConverterInterface) {
    let settings = self.settings
    guard settings.enabled, matchesSession(request), request.requestType() == .conversion,
      segments.conversionSegmentsSize > 0,
      augmenter.isReady
    else {
      return
    }
    let key = (0..<segments.conversionSegmentsSize).map { segments.conversionSegment($0).key }.joined()
    // The model reads the composition as displayed (preedit character form: "？", "（", as in its training
    // data; also what `prepare` saw) and its output gets Mozc's conversion character form, like Mozc's own
    // candidates (VariantsRewriter).
    let reading = CharacterFormManager.getCharacterFormManager().convertPreeditString(key)
    let context = conversionContext(segments)
    // Never wait here (main thread): a result still in flight was awaited before this key (`conversionWait`).
    let ready = augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount)
    // The wait (if any) that `conversionWait` did for this key; used once.
    let wait = state.withLock { s in
      defer { s.lastWait = nil }
      return s.lastWait.flatMap { $0.reading == reading && $0.context == context ? $0 : nil }
    }
    var record = ConversionRecord(
      reading: reading, context: context, texts: [], waited: wait?.waited ?? .zero, timedOut: false,
      error: nil, outcome: AIConversionMerger.Outcome())
    switch ready {
    case nil:
      if let error = wait?.error {
        record.error = error
      } else {
        record.timedOut = true
      }
    case let raw?:
      let allows = candidateRule(request)
      let (texts, dropped) = candidateTexts(raw, key: key, settings: settings, allows: allows)
      record.texts = texts
      record.unreadable = dropped
      record.outcome = AIConversionMerger.apply(
        texts, to: segments, request: request, converter: converter, maxCandidates: settings.candidateCount,
        allows: allows, keepsDictionaryWord: dictionaryWordRule())
    }
    let finished = record
    state.withLock {
      $0.lastConversion = request.incognitoMode() ? nil : finished
    }
    if debugLog.isEnabled && !request.incognitoMode() {
      let source: AIConversionDebugLog.Source =
        record.error != nil ? .error : record.timedOut ? .timeout : wait != nil ? .awaited : .ready
      let info = augmenter.resultInfo(reading: reading, context: context)
      var note = "waited=\(Int(AIConversionDebugLog.milliseconds(record.waited)))ms"
      if record.outcome.keptLearned > 0 { note += " keptLearned=\(record.outcome.keptLearned)" }
      if record.outcome.keptUserWords > 0 { note += " keptUserWords=\(record.outcome.keptUserWords)" }
      if record.outcome.keptDictionaryWords > 0 {
        note += " keptDictionaryWords=\(record.outcome.keptDictionaryWords)"
      }
      if !record.unreadable.isEmpty { note += " unreadable=\(record.unreadable)" }
      if let error = record.error { note += " error=\(error)" }
      note +=
        " segments="
        + (0..<segments.conversionSegmentsSize).map { segments.conversionSegment($0).key }
        .joined(separator: "|")
      debugLog.write(
        AIConversionDebugLog.Event(
          source: source, reading: reading, context: context, latency: info?.latency ?? record.waited,
          texts: record.texts, shown: Self.topValue(segments), note: note))
    }
  }

  /// The left context of a conversion: the session's (surrounding text + committed text), else Mozc's history.
  func conversionContext(_ segments: Segments) -> String {
    let session = state.withLock { $0.sessions[$0.activeSession] }
    if let session, session.hasExplicitContext || !session.committed.isEmpty {
      return Self.suffix(session.surrounding + session.committed)
    }
    return Self.suffix(segments.historyValue())
  }

  /// The joined top candidates of the conversion segments (what the preedit shows).
  static func topValue(_ segments: Segments) -> String {
    (0..<segments.conversionSegmentsSize).map {
      let segment = segments.conversionSegment($0)
      return segment.candidatesSize > 0 ? segment.candidate(0).value : segment.key
    }.joined()
  }

  // MARK: - Suggestion (called by AugmentingConverter inside evalCommand)

  /// Puts what the conversion key would show now (Mozc's conversion of the composition with the ready AI result
  /// merged, exactly as `augmentConversion` does it) first in Mozc's suggestion / prediction (marked "AI" unless it
  /// already was Mozc's first suggestion), so that
  /// the suggestion window shows the AI result while typing and SPACE gives the same text. Nothing changes when
  /// the AI result for the composition is not ready, for partial suggestion / prediction (cursor inside the
  /// composition) and for multi-segment results. Costs one Mozc conversion (a few ms) when a result is ready.
  func augmentSuggestion(
    _ request: ConversionRequest, _ segments: Segments, _ converter: any ConverterInterface, prepared: Segments? = nil
  ) {
    let type = request.requestType()
    // Suggestions from the user history: AI candidates committed by earlier versions were learned with the mark.
    AIConversionMerger.unmarkAI(segments)
    guard type == .suggestion || type == .prediction, segments.conversionSegmentsSize == 1, augmenter.isReady,
      matchesSession(request)
    else {
      return
    }
    let settings = self.settings
    guard settings.enabled else { return }
    // The conversion key converts the composition's conversion query (not the prediction query, which drops a
    // pending romaji consonant); without a ready result for it there is nothing the conversion key would show.
    let key = request.composer().getQueryForConversion()
    let forms = CharacterFormManager.getCharacterFormManager()
    let reading = forms.convertPreeditString(key)
    guard !reading.isEmpty else { return }
    let context = conversionContext(segments)
    func makeRequest() -> ConversionRequest {
      var options = ConversionRequest.Options()
      options.enableUserHistoryForConversion = request.options().enableUserHistoryForConversion
      options.requestType = .conversion
      return ConversionRequestBuilder().setConversionRequestView(request).setOptions(options)
        .setKey(key).build()
    }
    guard let raw = augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount)
    else {
      let session = state.withLock { s in
        s.sessions[s.activeSession]?.pendingSuggestion = (reading, context)
        return s.activeSession
      }
      if type == .suggestion, !request.options().incognitoMode,
        request.composer().getCursor() == request.composer().getLength()
      {
        prediction.withLock {
          $0 = Prediction(
            session: session, key: request.key(), reading: reading, context: context,
            cursor: request.composer().getCursor(), segment: FrozenSegment(segments.conversionSegment(0)),
            preparation: key.isEmpty ? nil : (converter as? Converter).map { Preparation($0, makeRequest(), segments) })
        }
      }
      return
    }
    guard !raw.isEmpty else { return }
    let conversionRequest = makeRequest()
    let conversion: Segments
    if let prepared, let concrete = converter as? Converter {
      conversion = prepared
      guard concrete.finishPreparedConversion(conversionRequest, conversion) else { return }
    } else {
      conversion = segments.copy()
      conversion.clearConversionSegments()
      guard converter.startConversion(conversionRequest, conversion) else { return }
    }
    guard conversion.conversionSegmentsSize > 0 else { return }
    // Only the literal-script tie-break in the merger can change the
    // winner based on lower candidates. In that case run the full filter.
    // Debug logs also report the complete list and any rejected readings.
    let allows = candidateRule(request)
    let log = debugLog.isEnabled && !request.incognitoMode()
    var (texts, dropped) = candidateTexts(raw, key: key, settings: settings, allows: allows, firstOnly: !log)
    guard let first = texts.first else { return }
    if !log, raw.count >= 3, texts.count == 1,
      AIConversionMerger.mayPreferThird(first, in: conversion)
    {
      (texts, dropped) = candidateTexts(raw, key: key, settings: settings, allows: allows)
    }
    let outcome = AIConversionMerger.apply(
      texts, to: conversion, request: conversionRequest, converter: converter,
      maxCandidates: 1, allows: allows,
      keepsDictionaryWord: dictionaryWordRule())
    let shown = Self.topValue(conversion)
    let segment = segments.mutableConversionSegment(0)
    let engineTop = segment.candidatesSize > 0 ? segment.candidate(0).value : ""
    if shown != engineTop && allows(key, shown) {
      AIConversionMerger.promote(shown, in: segment, to: 0)
      if type == .suggestion && !request.request().mixedConversion {
        let limit = max(1, Int(request.config().suggestionsSize))
        if segment.candidatesSize > limit { segment.eraseCandidates(limit, segment.candidatesSize - limit) }
      }
    }
    if debugLog.isEnabled && !request.incognitoMode() {
      let info = augmenter.resultInfo(reading: reading, context: context)
      var note = type == .suggestion ? "suggestion" : "prediction"
      if shown == engineTop { note += " same-as-engine-suggestion" }
      if outcome.keptLearned > 0 { note += " keptLearned=\(outcome.keptLearned)" }
      if outcome.keptUserWords > 0 { note += " keptUserWords=\(outcome.keptUserWords)" }
      if outcome.keptDictionaryWords > 0 { note += " keptDictionaryWords=\(outcome.keptDictionaryWords)" }
      if !dropped.isEmpty { note += " unreadable=\(dropped)" }
      debugLog.write(
        AIConversionDebugLog.Event(
          source: .suggestion, reading: reading, context: context,
          latency: info?.latency, texts: texts, shown: shown, note: note))
    }
  }

  /// If the AI result for the active session's composition is still being computed, a task that
  /// finishes when it is there: true if the suggestion should be re-requested (a new top-1). nil when AI
  /// conversion is off or nothing is in flight. The caller checks that the composition did not change meanwhile.
  public func suggestionUpdate() -> Task<Bool, Never>? {
    guard augmenter.isReady else { return nil }
    let request: (String, String, Bool)? = state.withLock { s in
      guard s.settings.enabled, let session = s.sessions[s.activeSession], !session.lastReading.isEmpty else {
        return nil
      }
      let context = Self.suffix(session.surrounding + session.committed)
      let pending = session.pendingSuggestion
      s.sessions[s.activeSession]?.pendingSuggestion = nil
      return (session.lastReading, context, pending?.reading == session.lastReading && pending?.context == context)
    }
    guard let (reading, context, missed) = request else { return nil }
    let update = augmenter.resultUpdate(reading: reading, context: context)
    guard missed else { return update }
    let job = prediction.withLock { saved -> Task<Void, Never>? in
      saved?.requested = true
      guard update != nil, let preparation = saved?.preparation else { return nil }
      let task = Task.detached(priority: .userInitiated) {
        guard !Task.isCancelled else { return }
        preparation.run()
      }
      saved?.job = task
      return task
    }
    if let update {
      guard let job else { return update }
      // Do not launch a second dictionary pass on the input thread when
      // the model wins the race. A new keystroke invalidates this snapshot.
      return Task {
        guard await update.value else { return false }
        await job.value
        return true
      }
    }
    if augmenter.readyResult(reading: reading, context: context, maxResults: 1)?.first != nil {
      return Task { true }
    }
    return nil
  }

  // MARK: - Waiting for an AI result in flight (before the conversion key is evaluated)

  /// Keys that start a conversion during composition (Mozc's default keymaps): SPACE and HENKAN without
  /// modifiers.
  static func isConversionKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && (key.specialKey == .space || key.specialKey == .henkan) && key.modifierKeys.isEmpty
      && !key.hasKeyCode
  }

  /// If `key` will convert the active session's composition and the AI result for it is not ready yet, a task
  /// that finishes when the result is ready or the model stalls. The caller awaits it
  /// and then evaluates the key, which picks the result up without waiting. nil: evaluate the key right away.
  public func conversionWait(for key: KeyEvent) -> Task<Void, Never>? {
    guard Self.isConversionKey(key), augmenter.isReady else { return nil }
    let request: (String, String, AIConversionSettings)? = state.withLock { s in
      // Zero in the evaluation CLI means cache-only. Do not queue SPACE or later keys behind a racing timer.
      guard s.settings.enabled, stallLimit > .zero,
        let session = s.sessions[s.activeSession], !session.lastReading.isEmpty
      else { return nil }
      return (session.lastReading, Self.suffix(session.surrounding + session.committed), s.settings)
    }
    guard let (reading, context, settings) = request,
      augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount) == nil
    else { return nil }
    let augmenter = self.augmenter
    let start = ContinuousClock.now
    let deadline = start + stallLimit
    return Task.detached { [weak self] in
      // A timeout cancels the task. Core ML finishes the current batch before observing cancellation.
      enum Event {
        case done(String?)
        case timeout
      }
      let (events, sink) = AsyncStream<Event>.makeStream()
      let work = Task.detached {
        do {
          _ = try await augmenter.convert(reading: reading, context: context, maxResults: settings.candidateCount)
          sink.yield(.done(nil))
        } catch {
          sink.yield(.done("\(error)"))
        }
      }
      let timer = Task.detached {
        try? await Task.sleep(until: deadline, clock: .continuous)
        sink.yield(.timeout)
      }
      var error: String?
      for await event in events {
        if case .done(let e) = event {
          error = e
        } else {
          work.cancel()
        }
        break
      }
      timer.cancel()
      sink.finish()
      let record = WaitRecord(reading: reading, context: context, waited: ContinuousClock.now - start, error: error)
      self?.state.withLock { $0.lastWait = record }
    }
  }

  /// Sends `key` through `client`, awaiting the AI result first if `key` is a conversion key whose result is
  /// still in flight (in-process clients: evaluation, self test, tests; the input controller queues keys itself).
  @MainActor
  public func sendKey(_ key: KeyEvent, context: Context? = nil, via client: any GenmaiClientProtocol) async -> Output? {
    if let wait = conversionWait(for: key) {
      await wait.value
    }
    return client.sendKey(key, context: context)
  }
}

// MARK: - Engine / converter decorators

/// Forwards every `EngineInterface` call to the Mozc engine; session converters get the AI hook.
public final class AugmentedEngine: EngineInterface {
  public let base: any EngineInterface
  private let converterProvider: () -> any ConverterInterface
  public let hook: AIConversionHook

  /// `engine`: the Mozc engine. Its converter is wrapped in `AugmentingConverter` for every new session.
  public init(_ engine: Engine, hook: AIConversionHook) {
    base = engine
    converterProvider = { engine.getConverter() }
    self.hook = hook
    if let dataManager = engine.getDataManager() {
      hook.attachReadingCheckData(
        dataManager, userDictionary: engine.getUserDictionary(), history: engine.getUserHistoryStorage())
    }
  }

  public func createEngineConverter() -> any EngineConverterInterface {
    EngineConverter(AugmentingConverter(converterProvider(), hook: hook))
  }

  public func getDataVersion() -> String { base.getDataVersion() }
  public func reload() -> Bool {
    hook.dictionaryChanged()
    return base.reload()
  }
  public func sync() -> Bool { base.sync() }
  public func wait() async -> Bool { await base.wait() }
  public func reloadAndWait() async -> Bool {
    let reloaded = await base.reloadAndWait()
    hook.dictionaryChanged()
    return reloaded
  }
  public func clearUserHistory() -> Bool {
    defer { hook.dictionaryChanged() }
    return base.clearUserHistory()
  }
  public func clearUserPrediction() -> Bool {
    defer { hook.dictionaryChanged() }
    return base.clearUserPrediction()
  }
  public func addUserHistory(_ key: String, _ value: String) -> Bool { base.addUserHistory(key, value) }
  public func getPosList() -> [String] { base.getPosList() }
  public func maybeReloadEngine(_ response: inout Genmai_EngineReloadResponse) -> Bool {
    base.maybeReloadEngine(&response)
  }
  public func clearOldSupplementalModels() { base.clearOldSupplementalModels() }
  public func sendEngineReloadRequest(_ request: Genmai_EngineReloadRequest) -> Bool {
    base.sendEngineReloadRequest(request)
  }
  public func sendSupplementalModelReloadRequest(_ request: Genmai_EngineReloadRequest) -> Bool {
    base.sendSupplementalModelReloadRequest(request)
  }
}

/// Mozc's converter plus the AI hook on `startConversion` (conversion key) and `startPrediction` (suggestion).
public final class AugmentingConverter: ConverterInterface {
  public let base: any ConverterInterface
  let hook: AIConversionHook

  public init(_ base: any ConverterInterface, hook: AIConversionHook) {
    self.base = base
    self.hook = hook
  }

  public func startConversion(_ request: ConversionRequest, _ segments: Segments) -> Bool {
    guard base.startConversion(request, segments) else {
      return false
    }
    hook.augmentConversion(request, segments, base)
    return true
  }

  public func startReverseConversion(_ segments: Segments, _ key: String) -> Bool {
    base.startReverseConversion(segments, key)
  }
  public func startPrediction(_ request: ConversionRequest, _ segments: Segments) -> Bool {
    hook.beginSuggestion(request)
    var prepared: Segments?
    let result =
      hook.restoreSuggestion(request, segments, prepared: &prepared) || base.startPrediction(request, segments)
    if result {
      hook.augmentSuggestion(request, segments, base, prepared: prepared)
    }
    return result
  }
  public func startPredictionWithPreviousSuggestion(
    _ request: ConversionRequest, _ previousSegment: Segment, _ segments: Segments
  ) -> Bool {
    hook.beginSuggestion(request)
    let result = base.startPredictionWithPreviousSuggestion(request, previousSegment, segments)
    if result {
      hook.augmentSuggestion(request, segments, base)
    }
    return result
  }
  public func prependCandidates(_ request: ConversionRequest, _ segment: Segment, _ segments: Segments) {
    base.prependCandidates(request, segment, segments)
  }
  public func finishConversion(_ request: ConversionRequest, _ segments: Segments) {
    AIConversionMerger.unmarkAI(segments)
    base.finishConversion(request, segments)
    hook.didFinishConversion()
  }
  public func cancelConversion(_ segments: Segments) { base.cancelConversion(segments) }
  public func resetConversion(_ segments: Segments) { base.resetConversion(segments) }
  public func revertConversion(_ segments: Segments) {
    base.revertConversion(segments)
    hook.dictionaryChanged()
  }
  public func deleteCandidateFromHistory(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int)
    -> Bool
  {
    let removed = base.deleteCandidateFromHistory(segments, segmentIndex, candidateIndex)
    if removed { hook.dictionaryChanged() }
    return removed
  }
  public func reconstructHistory(_ segments: Segments, _ precedingText: String) -> Bool {
    base.reconstructHistory(segments, precedingText)
  }
  public func commitSegmentValue(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int) -> Bool {
    base.commitSegmentValue(segments, segmentIndex, candidateIndex)
  }
  public func commitPartialSuggestionSegmentValue(
    _ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int, _ currentSegmentKey: String,
    _ newSegmentKey: String
  ) -> Bool {
    base.commitPartialSuggestionSegmentValue(
      segments, segmentIndex, candidateIndex, currentSegmentKey, newSegmentKey)
  }
  public func focusSegmentValue(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int) -> Bool {
    base.focusSegmentValue(segments, segmentIndex, candidateIndex)
  }
  public func commitSegments(_ segments: Segments, _ candidateIndex: [Int]) -> Bool {
    base.commitSegments(segments, candidateIndex)
  }
  public func resizeSegment(
    _ segments: Segments, _ request: ConversionRequest, _ segmentIndex: Int, _ offsetLength: Int
  ) -> Bool {
    base.resizeSegment(segments, request, segmentIndex, offsetLength)
  }
  public func resizeSegments(
    _ segments: Segments, _ request: ConversionRequest, _ startSegmentIndex: Int, _ newSizeArray: [UInt8]
  ) -> Bool {
    base.resizeSegments(segments, request, startSegmentIndex, newSizeArray)
  }
  public func commitContext(_ request: ConversionRequest) { base.commitContext(request) }
}
