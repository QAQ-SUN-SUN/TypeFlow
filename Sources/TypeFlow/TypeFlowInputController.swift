import AppKit
import Combine
import CRimeShim
import InputMethodKit

private struct GrabbedSegment {
    let text: String
    /// Start location in client UTF-16 coordinates, or nil if client does not support range replacement
    let startLocation: Int?
    let originalUTF16Length: Int
    let originalCharCount: Int
}

private struct ActiveReplacementSession {
    let id = UUID()
    let action: TransformAction
    let originalText: String
    var candidates: [String]
    var selectedIndex: Int
    /// Start location in client UTF-16 coordinates if supported
    let baseLocation: Int?
    var currentUTF16Length: Int
    var currentCharCount: Int
    let cursorRect: NSRect
    let result: LLMStreamResult
    let config: TypeFlowConfig
    let bundleID: String?
    let committedAt: TimeInterval
    let latencyMs: Int?
}

@objc(TypeFlowInputController)
public final class TypeFlowInputController: IMKInputController {
    private var automaticTask: Task<Void, Never>?
    private var capsTask: Task<Void, Never>?
    private var lastCapsTap: TimeInterval?
    private var shadowBuffer: String = ""
    private var activeSession: ActiveReplacementSession?
    private var preview: (code: String, config: TypeFlowConfig, task: Task<LLMStreamResult, Error>)?
    private var inFlightTask: Task<Void, Never>?

    // Local Rime session state (<10ms offline typing)
    private var rimeSessionID: TFRimeSessionId = 0
    private var lastUpdaterActivityUptime: TimeInterval = 0
    private var wasComposingInRime = false {
        didSet {
            if wasComposingInRime != oldValue {
                let composing = wasComposingInRime
                Task { @MainActor in
                    DesktopUpdater.shared.noteComposingChanged(composing)
                }
            }
        }
    }
    private var literalAddress = false
    private var calculatorInput: String?
    private var leftShiftDownAlone = false
    private var capitalizedWord = CapitalizedWordState()

    // Continuous learning & local reranking state (strictly filtered by LocalPrivacyRedactor)
    private var lastCommittedWord: String = ""
    private var activePreeditCode: String = ""
    private var activeOriginalTop1: String = ""
    private var currentRerankedIndexMap: [Int] = []
    private var currentDisplayedCandidates: [RimeCandidateItem] = []
    private var currentHighlightedDisplayIndex: Int = 0
    private var lastRimeSnapshot: RimeSnapshot = .empty
    private var abandonedPreeditCode: String = ""
    private var abandonedPreeditTime: TimeInterval = 0
    private var learningGeneration: UUID?
    private var sessionHints = SessionPreferences()
    private var pendingSelectedRank: Int?
    private let misselectionTracker = MisselectionTracker()
    private var recentCommittedWords: [String] = []
    private func displayedRank(_ index: Int) -> Int {
        ShortLearning.rank(page: lastRimeSnapshot.pageNo, pageSize: lastRimeSnapshot.pageSize, displayIndex: index)
    }

    private var currentPrevContext: String {
        let joined = recentCommittedWords.joined()
        var scalars: [UnicodeScalar] = []
        for scalar in joined.unicodeScalars.reversed() {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                scalars.append(scalar)
                if scalars.count == 12 { break }
            } else {
                break
            }
        }
        guard !scalars.isEmpty else { return "" }
        return String(String.UnicodeScalarView(scalars.reversed()))
    }

    private func appendRecentCommittedWord(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }),
              trimmed.count <= 6 else {
            recentCommittedWords.removeAll()
            return
        }
        recentCommittedWords.append(trimmed)
        if recentCommittedWords.count > 3 {
            recentCommittedWords.removeFirst(recentCommittedWords.count - 3)
        }
    }
    private var numericPunctuation = NumericPunctuationState()
    private var retypeDrafts = RetypeDraftBuffer()
    private var deletingCompositionDraft: RetypeDraft?
    private var committedDraft: RetypeDraft?
    private var committedDraftPrevText = ""
    private var committedDraftTime: TimeInterval = 0
    private var committedDraftRemaining = 0
    private var pendingMultiRetype: Task<Void, Never>?

    // Trim-commit ("以词定字") tracking: e.g., commit "词语" then Backspace "语" -> learn ci -> "词"
    private var recentCommitText: String = ""
    private var recentCommitCode: String = ""
    private var recentCommitPrevText: String = ""
    private var recentCommitTime: TimeInterval = 0
    private var recentCommitDeletedChars: Int = 0

    // Post-commit zero-keystroke next-word predictions
    private var predictionObserver: AnyCancellable?
    private var activePredictions: [String] = []
    private var predictionAnchor: String = ""
    private var passthroughPrefix: PassthroughPrefix?
    private var englishLookup: Task<Void, Never>?
    private var englishChoices: (range: NSRange, prefix: String, words: [String])?
    private var pendingEnglishSpace: (range: NSRange, word: String)?

    // Double-tap Right Shift detection
    private var rightShiftDownAlone = false
    private var lastRightShiftTapTime: TimeInterval = 0
    private let doubleTapThreshold: TimeInterval = 0.35

    private weak var lastClient: AnyObject?

    deinit {
        if rimeSessionID != 0 {
            RimeEngine.shared.destroySession(rimeSessionID)
            rimeSessionID = 0
        }
    }

    public override func recognizedEvents(_ sender: Any!) -> Int {
        let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        return Int(mask.rawValue)
    }

    public override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        predictionObserver = ConfigStore.shared.$config.map(\.enableNextWordPrediction)
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard !enabled, let self, !self.activePredictions.isEmpty else { return }
                self.clearPredictions(hideHUD: true)
            }
        if (sender as? IMKTextInput)?.bundleIdentifier() != Bundle.main.bundleIdentifier {
            Task { @MainActor in CompatibilityDiagnostics.shared.observe() }
        }
        lastClient = sender as AnyObject
        resetTransientState()

        let config = ConfigStore.shared.config
        var activeAsciiMode = false
        if config.enableLocalRime {
            rimeSessionID = RimeEngine.shared.ensureSession(rimeSessionID)
            if rimeSessionID != 0 {
                let bundleID = (sender as? IMKTextInput)?.bundleIdentifier()
                let remembered = bundleID.flatMap { UserDefaults.standard.object(forKey: "typeflow.ascii." + $0) as? Bool }
                let autoAscii = remembered ?? config.shouldAutoAscii(bundleID: bundleID)
                RimeEngine.shared.setAsciiMode(autoAscii, sessionID: rimeSessionID)
                if !config.enableShiftSpaceFullShape {
                    RimeEngine.shared.setFullShape(false, sessionID: rimeSessionID)
                }
                activeAsciiMode = autoAscii
            }
        }
        let clientRef = sender as? (IMKTextInput & NSObjectProtocol)
        Task { @MainActor [weak self, weak clientRef] in
            InputModeStatusBar.shared.onToggleMode = { [weak self, weak clientRef] in
                guard let self, self.rimeSessionID != 0 else { return }
                self.resetTypingContext()
                self.capitalizedWord.reset()
                let nextAscii = !RimeEngine.shared.isAsciiMode(sessionID: self.rimeSessionID)
                RimeEngine.shared.setAsciiMode(nextAscii, sessionID: self.rimeSessionID)
                if let id = clientRef?.bundleIdentifier() { UserDefaults.standard.set(nextAscii, forKey: "typeflow.ascii." + id) }
                InputModeStatusBar.shared.update(isAsciiMode: nextAscii)
                let rect = clientRef.map { self.caretRect(for: $0) } ?? .zero
                FloatingCandidatePanel.shared.show(
                    state: .modeIndicator(isAsciiMode: nextAscii),
                    near: rect,
                    autoHideAfter: 0.85
                )
            }
            InputModeStatusBar.shared.onOpenPreferences = {
                PreferencesWindowController.shared.show()
            }
            InputModeStatusBar.shared.onSyncLexicon = {
                let cfg = ConfigStore.shared.config
                Task { @MainActor in
                    await HostSyncClient.shared.syncNow(config: cfg)
                }
            }
            InputModeStatusBar.shared.onRedeployRime = {
                Task.detached(priority: .utility) {
                    _ = RimeEngine.shared.redeploy()
                }
            }
            InputModeStatusBar.shared.show(isAsciiMode: activeAsciiMode)
            HostSyncClient.shared.startBackgroundSyncLoop()
            ClipboardSyncClient.shared.start()
            DesktopUpdater.shared.noteInputSourceActive(true)
        }
    }

    public override func deactivateServer(_ sender: Any!) {
        if let client = sender as? (IMKTextInput & NSObjectProtocol) {
            flushRimeCompositionIfNeeded(client: client, commit: false)
        }
        predictionObserver = nil
        super.deactivateServer(sender)
        resetTransientState()
        Task { @MainActor in
            InputModeStatusBar.shared.scheduleHide()
            DesktopUpdater.shared.noteInputSourceActive(false)
        }
    }

    public override func commitComposition(_ sender: Any!) {
        if let client = sender as? (IMKTextInput & NSObjectProtocol) {
            let policy = LocalPrivacyRedactor.inputPolicy(bundleID: client.bundleIdentifier())
            flushRimeCompositionIfNeeded(client: client, commit: policy != .blocked)
        }
        super.commitComposition(sender)
        resetTransientState()
    }

    private func updateRimePrivacy(_ client: IMKTextInput & NSObjectProtocol) {
        let settings = ConfigStore.shared.config
        // Rime learns at commit time, before the IMK controller receives the final
        // text. Keep its own user dictionary private whenever a term list is active.
        let privateMode = !settings.enableLocalLearning || !settings.excludedLearningTerms.isEmpty
            || !settings.permitsLearning([], bundleID: client.bundleIdentifier())
        RimeEngine.shared.setPrivateMode(privateMode, sessionID: rimeSessionID)
    }

    private func flushRimeCompositionIfNeeded(client: IMKTextInput & NSObjectProtocol, commit: Bool) {
        guard wasComposingInRime, rimeSessionID != 0 else { return }
        let text: String
        if commit { updateRimePrivacy(client) }
        if commit, let rawText = RimeEngine.shared.commitComposition(sessionID: rimeSessionID) {
            text = removingBlockedCandidate(from: rawText)
        } else {
            RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
            text = ""
        }
        if !text.isEmpty {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            client.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
        }
        wasComposingInRime = false
    }

    private func resetTransientState() {
        passthroughPrefix = nil
        cancelPendingTriggers()
        preview?.task.cancel()
        preview = nil
        inFlightTask?.cancel()
        inFlightTask = nil
        finishFeedback()
        shadowBuffer = ""
        literalAddress = false
        calculatorInput = nil
        abandonedPreeditCode = ""
        lastCommittedWord = ""
        clearRecentTrimCommit()
        rightShiftDownAlone = false
        leftShiftDownAlone = false
        wasComposingInRime = false
        clearPredictions()
        capitalizedWord.reset()
        resetTypingContext()
        Task { @MainActor in
            FloatingCandidatePanel.shared.hide()
        }
    }

    private func resetTypingContext() {
        clearEnglish()
        numericPunctuation.observe(nil)
        lastCommittedWord = ""
        abandonedPreeditCode = ""
        recentCommittedWords.removeAll()
        misselectionTracker.reset()
        ConsecutivePhraseTracker.shared.resetChain()
        clearPredictions()
        clearRecentTrimCommit()
        resetRetypeDrafts()
    }

    private func resetRetypeDrafts() {
        retypeDrafts = RetypeDraftBuffer()
        deletingCompositionDraft = nil
        committedDraft = nil
        committedDraftPrevText = ""
        pendingMultiRetype?.cancel()
        pendingMultiRetype = nil
    }

    // MARK: - Event Handling

    public override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event, let client = sender as? (IMKTextInput & NSObjectProtocol) else {
            return false
        }
        if lastClient !== client {
            resetTransientState()
            lastClient = client
        }
        let previousPrefix = passthroughPrefix
        passthroughPrefix = nil
        guard RimeEngine.shared.beginTyping(waitForKey: event.type == .keyDown) else {
            if event.type == .keyDown, !wasComposingInRime, ConfigStore.shared.config.enableLocalRime,
               LocalPrivacyRedactor.inputPolicy(bundleID: client.bundleIdentifier()) != .blocked,
               let letter = PassthroughPrefix.letter(event.characters, flags: event.modifierFlags) {
                passthroughPrefix = PassthroughPrefix(previous: previousPrefix, letter: letter,
                                                       selection: client.selectedRange(), time: event.timestamp)
            }
            clearEnglish()
            leftShiftDownAlone = false
            rightShiftDownAlone = false
            return false
        }
        defer { RimeEngine.shared.endTyping() }
        let policy = LocalPrivacyRedactor.inputPolicy(bundleID: client.bundleIdentifier())
        if policy == .blocked {
            flushRimeCompositionIfNeeded(client: client, commit: false)
            resetTransientState()
            return false
        }

        // The shadow buffer is fallback input for AI transforms, never for local composition.
        defer { if policy == .localOnly { shadowBuffer = "" } }

        if event.type == .flagsChanged {
            automaticTask?.cancel()
            automaticTask = nil
            return handleFlagsChanged(event, client: client)
        }

        guard event.type == .keyDown else {
            return false
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastUpdaterActivityUptime >= 1.0 {
            lastUpdaterActivityUptime = uptime
            let composingNow = wasComposingInRime
            Task { @MainActor in
                DesktopUpdater.shared.noteTypingActivity(isComposing: composingNow)
            }
        }

        cancelPendingTriggers()
        // Any normal key cancels pending single Shift taps
        rightShiftDownAlone = false
        leftShiftDownAlone = false
        lastRightShiftTapTime = 0

        let pendingSpace = pendingEnglishSpace
        if englishChoices != nil && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if event.keyCode == 48 { return selectEnglish(0, client: client) }
            if event.keyCode == 53 { clearEnglish(); return true }
        }
        clearEnglish()

        // 1. If a request is in flight, Esc cancels it
        if inFlightTask != nil {
            if event.keyCode == 53 { // Escape
                cancelInFlight()
                return true
            }
            // Otherwise cancel in-flight and let user keep typing seamlessly
            cancelInFlight()
        }

        // 2. If candidate adjustment HUD is active, handle quick selection / revert
        if let session = activeSession {
            if handleActiveSessionKey(event, session: session, client: client) {
                return true
            } else {
                // Any other typing confirms current candidate and continues normal handling
                dismissActiveSession()
            }
        }

        // 3. Check configured hotkeys
        let config = ConfigStore.shared.config
        var flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if policy == .standard && config.convertHotkey.matches(event: event) {
            resetTypingContext()
            capitalizedWord.reset()
            triggerTransform(action: .convert, client: client)
            return true
        }

        // Option + Shift + Return -> Polish
        if policy == .standard && flags == [.option, .shift] && (event.keyCode == 36 || event.keyCode == 76) {
            resetTypingContext()
            capitalizedWord.reset()
            triggerTransform(action: .polish, client: client)
            return true
        }

        // Control + Option + Return -> Translate
        if policy == .standard && flags == [.control, .option] && (event.keyCode == 36 || event.keyCode == 76) {
            resetTypingContext()
            capitalizedWord.reset()
            triggerTransform(action: .translate, client: client)
            return true
        }

        preview?.task.cancel()
        preview = nil

        // 3.5. Zero-keystroke post-commit next-word predictions
        if !config.enableNextWordPrediction && !activePredictions.isEmpty {
            clearPredictions(hideHUD: true)
        }
        if !wasComposingInRime && !activePredictions.isEmpty {
            if event.keyCode == 53 && flags.isEmpty {
                clearPredictions(hideHUD: true)
                return true
            }
            if flags.isEmpty,
               let chars = event.charactersIgnoringModifiers,
               let digit = Int(chars),
               digit >= 1 && digit <= activePredictions.count {
                let chosen = activePredictions[digit - 1]
                commitPredictedWord(chosen, client: client)
                return true
            }
            clearPredictions(hideHUD: true)
        }

        // 4. Local Rime fast path (<10ms offline typing + CN/EN mixed input)
        if config.enableLocalRime && RimeEngine.shared.isAvailable {
            Task { @MainActor in HostSyncClient.shared.markTypingActivity() }

            let bundleID = client.bundleIdentifier()

            if learningGeneration != config.learningGeneration {
                resetTypingContext()
                sessionHints = SessionPreferences()
                learningGeneration = config.learningGeneration
            }

            // Track Backspace-trim right after committing a multi-char word (when not composing)
            if !wasComposingInRime && event.keyCode == 51 && flags.isEmpty {
                misselectionTracker.recordBackspace()
                ConsecutivePhraseTracker.shared.resetChain()
                let now = ProcessInfo.processInfo.systemUptime
                if recentCommitText.count >= 2 && (now - recentCommitTime) <= 3.5 {
                    recentCommitDeletedChars += 1
                    recentCommitTime = now
                } else {
                    clearRecentTrimCommit()
                }
            } else if !wasComposingInRime && recentCommitDeletedChars > 0 {
                flushPendingTrimCommit(bundleID: bundleID)
            }

            // Reset adaptive context trackers on non-composing cursor navigation or punctuation keys
            if !wasComposingInRime {
                let isCursorNavKey = [36, 76, 48, 53, 115, 116, 119, 121, 123, 124, 125, 126].contains(event.keyCode)
                let isPunctuationKey = event.characters.map { chars in
                    !chars.isEmpty && chars.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains)
                } ?? false
                if isCursorNavKey || isPunctuationKey {
                    misselectionTracker.reset()
                    ConsecutivePhraseTracker.shared.resetChain()
                    recentCommittedWords.removeAll()
                }
            }

            let previousSession = rimeSessionID
            rimeSessionID = RimeEngine.shared.ensureSession(previousSession)
            if previousSession != rimeSessionID && rimeSessionID != 0 {
                let remembered = bundleID.flatMap { UserDefaults.standard.object(forKey: "typeflow.ascii." + $0) as? Bool }
                RimeEngine.shared.setAsciiMode(remembered ?? config.shouldAutoAscii(bundleID: bundleID), sessionID: rimeSessionID)
            }
            updateRimePrivacy(client)
            if previousSession != rimeSessionID && wasComposingInRime {
                clearCompositionUI(client: client, clearMarkedText: true)
                resetTypingContext()
            }
            if rimeSessionID != 0 {
                if !RimeEngine.shared.isAsciiMode(sessionID: rimeSessionID) {
                    let key = event.characters ?? ""
                    let plain = flags.subtracting(.shift).isEmpty
                    let range = NSRange(location: NSNotFound, length: 0)
                    if let expression = calculatorInput {
                        var updated = expression
                        if plain && key.count == 1 && "0123456789.+-*/".contains(key) && expression.count < 100 {
                            updated += key
                        } else if flags.isEmpty && event.keyCode == 51 && !expression.isEmpty {
                            updated.removeLast()
                        } else {
                            client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: range)
                            calculatorInput = nil
                            if event.keyCode == 53 || (event.keyCode == 51 && expression.isEmpty) { return true }
                            let value = OfflineTools.calculate(expression)
                            client.insertText(value ?? "=" + expression, replacementRange: range)
                            if flags.isEmpty && [36, 49, 76].contains(event.keyCode) { return true }
                        }
                        if calculatorInput != nil {
                            calculatorInput = updated
                            client.setMarkedText("=" + updated, selectionRange: NSRange(location: updated.utf16.count + 1, length: 0), replacementRange: range)
                            return true
                        }
                    }
                    if plain && key == "=" && !wasComposingInRime {
                        calculatorInput = ""
                        client.setMarkedText("=", selectionRange: NSRange(location: 1, length: 0), replacementRange: range)
                        return true
                    }
                    let prefix = wasComposingInRime ? activePreeditCode.replacingOccurrences(of: " ", with: "") : ""
                    let startsAddress = (key == ":" && ["http", "https", "ftp", "mailto", "file"].contains(prefix.lowercased()))
                        || (key == "." && prefix.lowercased() == "www") || (key == "@" && !prefix.isEmpty)
                        || (key == "/" && prefix.isEmpty) || (key == "\\" && prefix.isEmpty)
                    if plain && key.utf8.count == 1 && key.utf8.allSatisfy({ (33...126).contains($0) })
                        && (literalAddress || startsAddress) {
                        literalAddress = true
                        if wasComposingInRime {
                            flushRimeCompositionIfNeeded(client: client, commit: false)
                            client.insertText(prefix + key, replacementRange: range)
                            Task { @MainActor in FloatingCandidatePanel.shared.hide() }
                            return true
                        }
                        updateShadowBuffer(with: event)
                        return false
                    }
                    literalAddress = false
                }
                let isChinese = !RimeEngine.shared.isAsciiMode(sessionID: rimeSessionID)
                let shiftSpace = event.keyCode == 49 && flags == [.shift]
                let returnKey = event.keyCode == 36 || event.keyCode == 76
                let hasShortcutModifier = !flags.subtracting(.shift).isEmpty
                if !config.enableShiftSpaceFullShape {
                    RimeEngine.shared.setFullShape(false, sessionID: rimeSessionID)
                } else if shiftSpace {
                    if !event.isARepeat {
                        let fullShape = RimeEngine.shared.snapshot(sessionID: rimeSessionID).isFullShape
                        RimeEngine.shared.setFullShape(!fullShape, sessionID: rimeSessionID)
                    }
                    capitalizedWord.reset()
                    return true
                }

                if isChinese {
                    let action = capitalizedWord.handle(
                        event.characters, backspace: event.keyCode == 51,
                        hasShortcutModifier: hasShortcutModifier, isComposing: wasComposingInRime,
                        rawInput: rawCompositionCode()
                    )
                    switch action {
                    case .rime:
                        break
                    case .passThrough:
                        numericPunctuation.observe(!hasShortcutModifier && flags.isEmpty ? event.characters : nil)
                        updateShadowBuffer(with: event)
                        return false
                    case .start(let rawPrefix):
                        if let rawPrefix {
                            commitRawComposition(rawPrefix, client: client)
                        } else {
                            resetTypingContext()
                        }
                        updateShadowBuffer(with: event)
                        return false
                    }
                }

                // Preserve the app's shortcuts and Return when there is no active composition.
                if flags.contains(.command) || (!wasComposingInRime && (hasShortcutModifier || returnKey || shiftSpace)) {
                    misselectionTracker.reset()
                    ConsecutivePhraseTracker.shared.resetChain()
                    recentCommittedWords.removeAll()
                    numericPunctuation.observe(nil)
                    observePassthrough(event, client: client)
                    return false
                }
                if returnKey && TypingKeyPolicy.commitsRawOnReturn(isChinese: isChinese, isComposing: wasComposingInRime, flags: flags) {
                    commitRawComposition(rawCompositionCode(), client: client)
                    return true
                }
                if shiftSpace {
                    flags = []
                }

                let preedit = activePreeditCode.isEmpty ? lastRimeSnapshot.commitTextPreview : activePreeditCode
                if isChinese && flags.subtracting(.shift).isEmpty,
                   let punctuation = numericPunctuation.halfWidth(
                       event.characters, preedit: wasComposingInRime ? preedit : nil
                   ), wasComposingInRime || caretStillFollowsDigit(client) {
                    if wasComposingInRime {
                        let text = RimeEngine.shared.commitComposition(sessionID: rimeSessionID)
                        _ = applyRimeKeyResult(RimeKeyResult(handled: true, committedText: text, snapshot: .empty), client: client)
                    }
                    client.insertText(punctuation, replacementRange: NSRange(location: NSNotFound, length: 0))
                    misselectionTracker.reset()
                    ConsecutivePhraseTracker.shared.resetChain()
                    recentCommittedWords.removeAll()
                    numericPunctuation.observe(nil)
                    shadowBuffer = ""
                    return true
                }
                numericPunctuation.observe(nil)
                if policy == .standard && isChinese && (config.enableLocalLearning || config.enableLearningUpload) {
                    trackDraftDeletion(event, flags: flags, client: client)
                }
                if wasComposingInRime && currentDisplayedCandidates.contains(where: {
                    LocalCandidateReranker.shared.isBlocked(code: activePreeditCode, text: $0.text)
                }) {
                    refreshFilteredCandidates(client: client)
                }

                // Capture potential retype signal on Backspace while composing
                if wasComposingInRime && event.keyCode == 51 && flags.isEmpty {
                    let clean = activePreeditCode.replacingOccurrences(of: " ", with: "")
                    if config.enableLocalLearning || config.enableLearningUpload,
                       clean.count >= 3 && abandonedPreeditCode.isEmpty,
                       config.permitsLearning(
                           [clean, activeOriginalTop1], context: lastCommittedWord, bundleID: bundleID
                       ) {
                        abandonedPreeditCode = clean
                        abandonedPreeditTime = ProcessInfo.processInfo.systemUptime
                    }
                }

                if isChinese && wasComposingInRime && currentDisplayedCandidates.indices.contains(currentHighlightedDisplayIndex),
                   let shortcut = TypingKeyPolicy.candidateShortcut(event.characters, keyCode: event.keyCode, flags: flags) {
                    let candidate = currentDisplayedCandidates[currentHighlightedDisplayIndex]
                    switch shortcut {
                    case .character(let edge):
                        commitCandidateCharacter(candidate, edge: edge, client: client)
                    case .delete:
                        deleteCandidate(candidate, client: client)
                    }
                    return true
                }

                if isChinese, let punctuation = TypingKeyPolicy.programmerPunctuation(
                    event.characters, enabled: config.enableProgrammerPunctuation, hasShortcutModifier: hasShortcutModifier
                ) {
                    if wasComposingInRime {
                        let text = RimeEngine.shared.commitComposition(sessionID: rimeSessionID)
                        _ = applyRimeKeyResult(RimeKeyResult(handled: true, committedText: text, snapshot: .empty), client: client)
                    }
                    client.insertText(punctuation, replacementRange: NSRange(location: NSNotFound, length: 0))
                    misselectionTracker.reset()
                    ConsecutivePhraseTracker.shared.resetChain()
                    recentCommittedWords.removeAll()
                    numericPunctuation.observe(nil)
                    updateShadowBuffer(with: event)
                    return true
                }

                if !wasComposingInRime && isChinese && config.enableAutoPairPunctuation && flags.subtracting(.shift).isEmpty,
                   let key = event.characters,
                   let pair = OfflineTools.autoPairPunctuation(for: key) {
                    client.insertText(pair, replacementRange: NSRange(location: NSNotFound, length: 0))
                    sendLeftArrow()
                    misselectionTracker.reset()
                    ConsecutivePhraseTracker.shared.resetChain()
                    recentCommittedWords.removeAll()
                    clearPredictions(hideHUD: true)
                    numericPunctuation.observe(nil)
                    shadowBuffer = ""
                    return true
                }

                // Honor arrow keys & reranked candidate order when composing
                if wasComposingInRime && flags.isEmpty {
                    // Right (124) or Down (125): move highlight forward (or turn to next page)
                    if event.keyCode == 124 || event.keyCode == 125 {
                        if currentHighlightedDisplayIndex + 1 < currentDisplayedCandidates.count {
                            currentHighlightedDisplayIndex += 1
                            refreshComposingHUD(client: client)
                            return true
                        } else if !lastRimeSnapshot.isLastPage {
                            let pageRes = RimeEngine.shared.turnPage(next: true, sessionID: rimeSessionID)
                            currentHighlightedDisplayIndex = 0
                            _ = applyRimeKeyResult(pageRes, client: client)
                            return true
                        }
                        return true
                    }

                    // Left (123) or Up (126): move highlight backward (or turn to previous page)
                    if event.keyCode == 123 || event.keyCode == 126 {
                        if currentHighlightedDisplayIndex > 0 {
                            currentHighlightedDisplayIndex -= 1
                            refreshComposingHUD(client: client)
                            return true
                        } else if lastRimeSnapshot.pageNo > 0 {
                            let pageRes = RimeEngine.shared.turnPage(next: false, sessionID: rimeSessionID)
                            _ = applyRimeKeyResult(pageRes, client: client)
                            if !currentDisplayedCandidates.isEmpty {
                                currentHighlightedDisplayIndex = currentDisplayedCandidates.count - 1
                                refreshComposingHUD(client: client)
                            }
                            return true
                        }
                        return true
                    }

                    var displayChoice: Int? = nil
                    if event.keyCode == 49, currentRerankedIndexMap.indices.contains(currentHighlightedDisplayIndex) {
                        displayChoice = currentHighlightedDisplayIndex
                    } else if let chars = event.charactersIgnoringModifiers,
                              let digit = Int(chars),
                              digit >= 1 && digit <= currentRerankedIndexMap.count {
                        displayChoice = digit - 1
                    }

                    if let choice = displayChoice {
                        let origIdx = currentRerankedIndexMap[choice]
                        if origIdx == -1 {
                            let text = currentDisplayedCandidates[choice].text
                            flushRimeCompositionIfNeeded(client: client, commit: false)
                            clearCompositionUI(client: client, clearMarkedText: false)
                            shadowBuffer = ""
                            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                            return true
                        }
                        if origIdx == -2 {
                            commitPersonalSuggestion(at: choice, client: client)
                            return true
                        }
                        pendingSelectedRank = displayedRank(choice)
                        let selRes = RimeEngine.shared.selectCandidate(index: origIdx, sessionID: rimeSessionID)
                        if applyRimeKeyResult(selRes, client: client) {
                            return true
                        }
                    }
                    if displayChoice == nil && currentDisplayedCandidates.count < lastRimeSnapshot.candidates.count,
                       event.keyCode == 49 || event.charactersIgnoringModifiers.flatMap(Int.init).map({ (1...9).contains($0) }) == true {
                        return true
                    }
                }

                if policy == .localOnly && !isChinese && !wasComposingInRime { return false }
                if !isChinese && !wasComposingInRime && !config.isDeveloperApp(bundleID: bundleID) {
                    return handleEnglish(event, client: client, pendingSpace: pendingSpace)
                }
                if !isChinese && !wasComposingInRime && (config.enableAutoPauseTrigger || config.enableAutoBoundaryTrigger) {
                    observePassthrough(event, client: client)
                    return false
                }
                if isChinese, !wasComposingInRime, let prefix = previousPrefix,
                   PassthroughPrefix.letter(event.characters, flags: event.modifierFlags) != nil,
                   prefix.continues(at: client.selectedRange(), time: event.timestamp),
                   Self.matches(client, range: prefix.range, original: prefix.text),
                   let restored = RimeEngine.shared.restorePrefix(prefix.text, sessionID: rimeSessionID) {
                    _ = applyRimeKeyResult(restored, client: client, replacementRange: prefix.range)
                }
                pendingSelectedRank = nil
                let result = RimeEngine.shared.processEvent(event, sessionID: rimeSessionID, unshiftSpace: shiftSpace)
                // Some sessions accept a key before the first usable context is ready.
                // Do not consume a starting letter unless the client can see its effect.
                if isChinese, !wasComposingInRime, !result.hasVisibleOutput,
                   let letter = PassthroughPrefix.letter(event.characters, flags: event.modifierFlags) {
                    RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
                    passthroughPrefix = PassthroughPrefix(previous: previousPrefix, letter: letter,
                                                          selection: client.selectedRange(), time: event.timestamp)
                    return false
                }
                if !result.snapshot.isComposing, let draft = deletingCompositionDraft {
                    if result.committedText == nil {
                        retypeDrafts.append(draft, at: ProcessInfo.processInfo.systemUptime)
                    }
                    deletingCompositionDraft = nil
                }
                if applyRimeKeyResult(result, client: client) {
                    return true
                }
                if isChinese && flags.isEmpty && !wasComposingInRime {
                    numericPunctuation.observe(event.characters)
                }
            }
        } else {
            resetTypingContext()
            capitalizedWord.reset()
        }

        // 5. Only verified pass-through ranges can be replaced automatically.
        observePassthrough(event, client: client)
        return false
    }

    private func rawCompositionCode() -> String? {
        TypingKeyPolicy.rawASCII(
            input: RimeEngine.shared.rawInput(sessionID: rimeSessionID), preedit: activePreeditCode
        )
    }

    private func commitRawComposition(_ text: String?, client: IMKTextInput & NSObjectProtocol) {
        RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
        resetTypingContext()
        clearCompositionUI(client: client, clearMarkedText: text == nil)
        if let text {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        shadowBuffer = text ?? ""
    }

    private func clearCompositionUI(client: IMKTextInput & NSObjectProtocol, clearMarkedText: Bool, hideHUD: Bool = true) {
        wasComposingInRime = false
        activePreeditCode = ""
        activeOriginalTop1 = ""
        currentRerankedIndexMap = []
        currentDisplayedCandidates = []
        currentHighlightedDisplayIndex = 0
        pendingSelectedRank = nil
        lastRimeSnapshot = .empty
        if clearMarkedText {
            client.setMarkedText(
                "", selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
        }
        if hideHUD {
            Task { @MainActor in FloatingCandidatePanel.shared.hide() }
        }
    }

    private func clearEnglish() {
        englishLookup?.cancel()
        englishLookup = nil
        pendingEnglishSpace = nil
        if englishChoices != nil {
            englishChoices = nil
            Task { @MainActor in
                if case .english = FloatingCandidatePanel.shared.model.state { FloatingCandidatePanel.shared.hide() }
            }
        }
    }

    private func selectEnglish(_ index: Int, client: IMKTextInput & NSObjectProtocol) -> Bool {
        guard let choices = englishChoices, choices.words.indices.contains(index),
              lastClient === client, Self.matches(client, range: choices.range, original: choices.prefix) else {
            clearEnglish()
            return false
        }
        let word = choices.words[index]
        clearEnglish()
        cancelPendingTriggers()
        client.insertText(word, replacementRange: choices.range)
        shadowBuffer = ""
        if ConfigStore.shared.config.englishAutoSpace {
            pendingEnglishSpace = (NSRange(location: choices.range.location, length: word.utf16.count), word)
        }
        return true
    }

    private func handleEnglish(_ event: NSEvent, client: IMKTextInput & NSObjectProtocol,
                               pendingSpace: (range: NSRange, word: String)?) -> Bool {
        let config = ConfigStore.shared.config
        let selection = client.selectedRange()
        guard let letter = event.characters, letter.utf8.count == 1, letter.first?.isLetter == true,
              selection.length == 0, selection.location != NSNotFound else {
            observePassthrough(event, client: client)
            return false
        }
        let length = min(selection.location, 64)
        let range = NSRange(location: selection.location - length, length: length)
        let before = length == 0 ? "" : client.attributedSubstring(from: range)?.string
        guard let before, before.utf16.count == length else {
            observePassthrough(event, client: client)
            return false
        }
        let separate = config.englishAutoSpace && pendingSpace.map {
            Self.matches(client, range: $0.range, original: $0.word)
        } == true
        let input = EnglishInput(before: before, atDocumentStart: range.location == 0, letter: letter,
                                 capitalize: config.englishAutoCapitalize, separate: separate)
        if input.output == letter {
            observePassthrough(event, client: client)
        } else {
            client.insertText(input.output, replacementRange: NSRange(location: NSNotFound, length: 0))
            shadowBuffer = String((shadowBuffer + input.output).suffix(300))
        }
        let prefix = input.prefix
        if (2...47).contains(prefix.utf16.count) {
            let end = selection.location + input.output.utf16.count
            let target = NSRange(location: end - prefix.utf16.count, length: prefix.utf16.count)
            englishLookup = Task { @MainActor [weak self, weak client] in
                let lexicon = await EnglishLexicon.bundled.value
                guard !Task.isCancelled, let self, let client, self.lastClient === client else { return }
                let words = lexicon.candidates(prefix)
                guard !words.isEmpty else { return }
                self.englishChoices = (target, prefix, words)
                let panel = FloatingCandidatePanel.shared
                panel.model.onSelectCandidate = { [weak self, weak client] index in
                    guard let self, let client, self.englishChoices?.range == target, self.englishChoices?.prefix == prefix else { return }
                    _ = self.selectEnglish(index, client: client)
                }
                panel.show(state: .english(words), near: self.caretRect(for: client), autoHideAfter: 4) { [weak self] in
                    self?.englishChoices = nil
                }
            }
        }
        return input.output != letter
    }

    private func caretStillFollowsDigit(_ client: IMKTextInput & NSObjectProtocol) -> Bool {
        let selection = client.selectedRange()
        if selection.location == NSNotFound { return true }
        guard selection.length == 0, selection.location > 0 else { return false }
        let range = NSRange(location: selection.location - 1, length: 1)
        guard let before = client.attributedSubstring(from: range)?.string else { return true }
        return before.last.map { "0123456789".contains($0) } ?? false
    }

    private func commitCandidateCharacter(
        _ candidate: RimeCandidateItem, edge: CandidateCharacterEdge, client: IMKTextInput & NSObjectProtocol
    ) {
        guard let character = edge.character(in: candidate.text) else { return }
        let text = String(character)
        let isSynthetic = currentRerankedIndexMap.indices.contains(currentHighlightedDisplayIndex)
            && currentRerankedIndexMap[currentHighlightedDisplayIndex] == -1
        if isSynthetic {
            flushRimeCompositionIfNeeded(client: client, commit: false)
            clearCompositionUI(client: client, clearMarkedText: false)
            shadowBuffer = ""
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            return
        }
        let code = activePreeditCode
        let prev = lastCommittedWord
        let top1 = activeOriginalTop1
        let rank = displayedRank(currentHighlightedDisplayIndex)
        let bundleID = client.bundleIdentifier()
        let settings = ConfigStore.shared.config
        let sensitive = !settings.permitsLearning(
            [text, candidate.text, code, prev, top1], context: prev, bundleID: bundleID
        )
        RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
        _ = applyRimeKeyResult(RimeKeyResult(handled: true, committedText: nil, snapshot: .empty), client: client)
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        shadowBuffer = ""
        resetTypingContext()
        numericPunctuation.observe(text)
        guard !sensitive, settings.enableLocalLearning || settings.enableLearningUpload else { return }
        lastCommittedWord = text
        guard !code.isEmpty else { return }
        Task { @MainActor in
            guard settings.learningGeneration == ConfigStore.shared.config.learningGeneration else { return }
            if candidate.text.count == 1 {
                HostSyncClient.shared.recordCommit(code: code, text: text, rank: rank, top1: top1, prevText: prev, bundleID: bundleID)
            } else {
                HostSyncClient.shared.recordTrimCommit(
                    originalCode: code, originalText: candidate.text, keptText: text,
                    deletedCount: candidate.text.count - 1, prevText: prev, bundleID: bundleID, keepLast: edge == .last
                )
            }
        }
    }

    private func deleteCandidate(_ candidate: RimeCandidateItem, client: IMKTextInput & NSObjectProtocol) {
        let code = activePreeditCode
        let prev = lastCommittedWord
        let text = candidate.text
        guard (1...120).contains(text.unicodeScalars.count), text.rangeOfCharacter(from: .controlCharacters) == nil,
              text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              !LocalPrivacyRedactor.shouldDropEvent(
                  fields: [text, code, prev], contextHint: prev, bundleID: client.bundleIdentifier()
              ) else { return }
        let bundleID = client.bundleIdentifier()
        let settings = ConfigStore.shared.config
        LocalCandidateReranker.shared.blockLocalTerm(text)
        refreshFilteredCandidates(client: client)
        Task { @MainActor in
            guard settings.learningGeneration == ConfigStore.shared.config.learningGeneration else { return }
            await HostSyncClient.shared.syncLocalDeletion(text: text, bundleID: bundleID)
        }
    }

    private func refreshFilteredCandidates(client: IMKTextInput & NSObjectProtocol) {
        _ = rankCurrentPage(bundleID: client.bundleIdentifier())
        if lastRimeSnapshot.pageNo == 0 {
            let injected = EmojiSuggester.inject(
                into: currentDisplayedCandidates,
                indexMap: currentRerankedIndexMap,
                compactCode: activePreeditCode,
                enabled: ConfigStore.shared.config.enableEmojiSuggestions,
                isBlocked: { LocalCandidateReranker.shared.isBlocked(code: self.activePreeditCode, text: $0) }
            )
            currentDisplayedCandidates = injected.items
            currentRerankedIndexMap = injected.indexMap
        }
        currentHighlightedDisplayIndex = min(currentHighlightedDisplayIndex, max(0, currentDisplayedCandidates.count - 1))
        refreshComposingHUD(client: client)
    }

    private func trackDraftDeletion(
        _ event: NSEvent, flags: NSEvent.ModifierFlags, client: IMKTextInput & NSObjectProtocol
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if wasComposingInRime {
            if flags.isEmpty && [51, 53, 117].contains(event.keyCode) {
                if deletingCompositionDraft == nil {
                    let text = currentDisplayedCandidates.indices.contains(currentHighlightedDisplayIndex)
                        ? currentDisplayedCandidates[currentHighlightedDisplayIndex].text
                        : lastRimeSnapshot.commitTextPreview
                    deletingCompositionDraft = filteredDraft(
                        text: text, code: activePreeditCode, client: client
                    ) ?? filteredDraft(text: lastRimeSnapshot.commitTextPreview, code: activePreeditCode, client: client)
                }
            } else {
                deletingCompositionDraft = nil
            }
            return
        }

        if let draft = committedDraft, now - committedDraftTime <= RetypeDraftBuffer.window {
            if flags == [.command] && event.charactersIgnoringModifiers == "a" {
                return
            }
            if flags.isEmpty && [51, 117].contains(event.keyCode) {
                let selection = client.selectedRange()
                if selection.length > 0 && selection.location != NSNotFound {
                    if client.attributedSubstring(from: selection)?.string == draft.text {
                        committedDraftRemaining = 0
                    } else {
                        resetRetypeDrafts()
                        return
                    }
                } else if event.keyCode == 51 {
                    if selection.location != NSNotFound {
                        guard selection.location >= committedDraftRemaining else {
                            resetRetypeDrafts()
                            return
                        }
                        let range = NSRange(
                            location: selection.location - committedDraftRemaining, length: committedDraftRemaining
                        )
                        if let before = client.attributedSubstring(from: range)?.string,
                           before != String(draft.text.prefix(committedDraftRemaining)) {
                            resetRetypeDrafts()
                            return
                        }
                    }
                    committedDraftRemaining -= 1
                } else {
                    resetRetypeDrafts()
                    return
                }
                pendingMultiRetype?.cancel()
                pendingMultiRetype = nil
                if committedDraftRemaining == 0 {
                    retypeDrafts.append(draft, at: now)
                    committedDraft = nil
                    lastCommittedWord = committedDraftPrevText
                }
                return
            }
        }
        if committedDraft != nil || !flags.subtracting(.shift).isEmpty || [36, 76, 115, 116, 119, 121, 123, 124, 125, 126].contains(event.keyCode) {
            retypeDrafts = RetypeDraftBuffer()
            committedDraft = nil
        }
    }

    private func filteredDraft(
        text: String, code: String, client: IMKTextInput & NSObjectProtocol
    ) -> RetypeDraft? {
        guard let draft = RetypeDraft(text: text, code: code),
              ConfigStore.shared.config.permitsLearning(
                  [draft.text, draft.code], context: lastCommittedWord, bundleID: client.bundleIdentifier()
              ) else { return nil }
        return draft
    }

    private func trackDraftCommit(
        text: String, code: String, prev: String, now: TimeInterval, client: IMKTextInput & NSObjectProtocol
    ) -> Bool {
        guard let final = filteredDraft(text: text, code: code, client: client) else {
            retypeDrafts = RetypeDraftBuffer()
            committedDraft = nil
            return false
        }
        committedDraft = final
        committedDraftPrevText = prev
        committedDraftTime = now
        committedDraftRemaining = text.count
        let drafts = retypeDrafts.recent(at: now)
        guard !drafts.isEmpty else { return false }
        let bundleID = client.bundleIdentifier()
        let generation = ConfigStore.shared.config.learningGeneration
        pendingMultiRetype?.cancel()
        // Compute before scheduling. The delayed task captures only the changed span.
        guard let correction = drafts.reversed().compactMap({ RetypeCorrection.extract(from: $0, final: final) }).first else {
            return true
        }
        pendingMultiRetype = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(RetypeDraftBuffer.window * 1_000_000_000))
            } catch {
                return
            }
            guard generation == ConfigStore.shared.config.learningGeneration else { return }
            if correction.wrong != correction.right {
                HostSyncClient.shared.recordRetype(abandonedCode: correction.wrong, finalCode: correction.right,
                                                  finalText: correction.text, prevText: "", bundleID: bundleID)
            }
            HostSyncClient.shared.recordCommit(code: correction.right, text: correction.text, rank: 2,
                                              top1: "", prevText: "", bundleID: bundleID)
        }
        return true
    }

    private func applyRimeKeyResult(_ result: RimeKeyResult, client: IMKTextInput & NSObjectProtocol,
                                    replacementRange: NSRange = NSRange(location: NSNotFound, length: 0)) -> Bool {
        var justCommitted: String? = nil
        if let committed = result.committedText, !committed.isEmpty {
            let visible = removingBlockedCandidate(from: committed)
            if visible != committed {
                resetTypingContext()
                _ = applyRimeKeyResult(
                    RimeKeyResult(handled: true, committedText: nil, snapshot: result.snapshot), client: client
                )
                if !visible.isEmpty {
                    client.insertText(visible, replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                return true
            }
            let settings = ConfigStore.shared.config
            client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0))
            justCommitted = committed
            if client.bundleIdentifier() != Bundle.main.bundleIdentifier {
                Task { @MainActor in CompatibilityDiagnostics.shared.observe(commit: true) }
            }
            numericPunctuation.observe(committed)
            shadowBuffer = ""

            // Record non-sensitive commit & retype events locally and queue for VPS sync
            let bundleID = client.bundleIdentifier()
            let codeUsed = activePreeditCode.replacingOccurrences(of: " ", with: "")
            let top1Used = activeOriginalTop1
            let rankUsed = pendingSelectedRank ?? displayedRank(currentDisplayedCandidates.firstIndex { $0.text == committed } ?? 0)
            let prevUsed = lastCommittedWord
            let prevCtxUsed = currentPrevContext
            let now = ProcessInfo.processInfo.systemUptime
            let abandoned = (now - abandonedPreeditTime <= 4.0) ? abandonedPreeditCode : ""
            let isPurePunctuation = !committed.isEmpty && committed.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains)

            if isPurePunctuation || !(settings.enableLocalLearning || settings.enableLearningUpload) || !settings.permitsLearning(
                [committed, codeUsed, top1Used], context: prevCtxUsed.isEmpty ? prevUsed : prevCtxUsed, bundleID: bundleID
            ) {
                lastCommittedWord = ""
                abandonedPreeditCode = ""
                recentCommittedWords.removeAll()
                misselectionTracker.reset()
                ConsecutivePhraseTracker.shared.resetChain()
                clearRecentTrimCommit()
                resetRetypeDrafts()
            } else {
                flushPendingTrimCommit(bundleID: bundleID)
                let correction = !codeUsed.isEmpty
                    ? misselectionTracker.consumeCorrectionIfMatched(code: codeUsed, rightText: committed)
                    : nil
                if let correction {
                    let wrongWasLearned = LocalCandidateReranker.shared.isPinned(code: correction.code, text: correction.wrongText)
                        || LocalCandidateReranker.shared.suggestedPersonalTerms(
                            forCode: correction.code, prevText: correction.prevText, limit: 5
                        ).contains(correction.wrongText)
                    TypingMetricsStore.shared.recordQuickDeleteRetype(wasLearned: wrongWasLearned)
                    TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                }
                let multiRetype = trackDraftCommit(
                    text: committed, code: activePreeditCode, prev: prevUsed, now: now, client: client
                )
                if settings.enableLocalLearning && !multiRetype &&
                    !LocalCandidateReranker.shared.isBlocked(code: codeUsed, text: committed) {
                    sessionHints.record(category: MacAppCategory.classify(bundleID), code: codeUsed,
                                        word: committed, previous: prevUsed)
                }
                if !codeUsed.isEmpty {
                    let wasLearned = LocalCandidateReranker.shared.isPinned(code: codeUsed, text: committed)
                        || LocalCandidateReranker.shared.suggestedPersonalTerms(
                            forCode: codeUsed, prevText: prevUsed, limit: 5
                        ).contains(committed)
                    let isInitials = TypingMetricsStore.classifyMode(code: codeUsed, text: committed) == .initials
                    let savedKeys = isInitials ? max(0, committed.count * 2 - codeUsed.count) : 0
                    TypingMetricsStore.shared.recordCommit(
                        code: codeUsed,
                        text: committed,
                        rank: rankUsed,
                        wasRecalled: false,
                        wasLearned: wasLearned,
                        savedKeystrokes: savedKeys
                    )
                    misselectionTracker.recordCommit(code: codeUsed, text: committed, rank: rankUsed, prevText: prevUsed)
                    if settings.enableLocalLearning {
                        let promoted = ConsecutivePhraseTracker.shared.recordCommit(code: codeUsed, text: committed)
                        for item in promoted {
                            LocalCandidateReranker.shared.registerSpeculativePhrase(code: item.code, text: item.phrase)
                        }
                    }
                }
                lastCommittedWord = ShortLearning.word(committed, limit: 6) ? committed : ""
                appendRecentCommittedWord(committed)
                if committed.count >= 2 && committed.count <= 4 && !codeUsed.isEmpty {
                    recentCommitText = committed
                    recentCommitCode = codeUsed
                    recentCommitPrevText = prevUsed
                    recentCommitTime = now
                    recentCommitDeletedChars = 0
                } else {
                    clearRecentTrimCommit()
                }
                Task { @MainActor in
                    guard settings.learningGeneration == ConfigStore.shared.config.learningGeneration else { return }
                    if let correction {
                        HostSyncClient.shared.recordMisselect(
                            code: correction.code,
                            wrongText: correction.wrongText,
                            rightText: correction.rightText,
                            wrongRank: correction.wrongRank,
                            rightRank: rankUsed,
                            prevText: correction.prevText,
                            bundleID: bundleID ?? ""
                        )
                    }
                    if !multiRetype && !codeUsed.isEmpty {
                        HostSyncClient.shared.recordCommit(
                            code: codeUsed,
                            text: committed,
                            rank: rankUsed,
                            top1: top1Used,
                            prevText: prevUsed,
                            prevContext: prevCtxUsed,
                            bundleID: bundleID
                        )
                    }
                    if !multiRetype && !abandoned.isEmpty && !codeUsed.isEmpty && abandoned != codeUsed {
                        HostSyncClient.shared.recordRetype(
                            abandonedCode: abandoned,
                            finalCode: codeUsed,
                            finalText: committed,
                            prevText: prevUsed,
                            bundleID: bundleID
                        )
                    }
                }
                abandonedPreeditCode = ""
            }
            activePreeditCode = ""
            activeOriginalTop1 = ""
            currentRerankedIndexMap = []
            currentDisplayedCandidates = []
            pendingSelectedRank = nil
        }

        let snap = result.snapshot
        let asciiNow = snap.isAsciiMode
        Task { @MainActor in
            InputModeStatusBar.shared.update(isAsciiMode: asciiNow)
        }
        if snap.isComposing {
            clearPredictions()
            numericPunctuation.observe(nil)
            let preeditOrPageChanged = (snap.preedit != activePreeditCode) || (snap.pageNo != lastRimeSnapshot.pageNo) || !wasComposingInRime
            wasComposingInRime = true
            let displayPreedit = snap.preedit.isEmpty ? snap.commitTextPreview : snap.preedit
            activePreeditCode = snap.preedit
            lastRimeSnapshot = snap

            let settings = ConfigStore.shared.config
            let bundleID = client.bundleIdentifier()
            let category = MacAppCategory.classify(bundleID)
            let useHints = rankCurrentPage(bundleID: bundleID)
            let hints = sessionHints
            if snap.pageNo == 0, let value = OfflineTools.calendar(snap.preedit.replacingOccurrences(of: " ", with: "")),
               !LocalCandidateReranker.shared.isBlocked(code: snap.preedit, text: value) {
                currentDisplayedCandidates.insert(RimeCandidateItem(id: -1, text: value, comment: ""), at: 0)
                currentRerankedIndexMap.insert(-1, at: 0)
            }
            if snap.pageNo == 0 {
                let injected = EmojiSuggester.inject(
                    into: currentDisplayedCandidates,
                    indexMap: currentRerankedIndexMap,
                    compactCode: snap.preedit,
                    enabled: settings.enableEmojiSuggestions,
                    isBlocked: { LocalCandidateReranker.shared.isBlocked(code: snap.preedit, text: $0) }
                )
                currentDisplayedCandidates = injected.items
                currentRerankedIndexMap = injected.indexMap
            }
            if useHints, snap.pageNo == 0, (1...8).contains(currentDisplayedCandidates.count),
               let next = hints.complete(category: category, previous: lastCommittedWord, prefix: snap.preedit),
               !currentDisplayedCandidates.contains(where: { $0.text == next.word }),
               !LocalCandidateReranker.shared.isBlocked(code: next.code, text: next.word),
               !LocalCandidateReranker.shared.isBlocked(code: snap.preedit, text: next.word),
               !LocalCandidateReranker.shared.isBlocked(text: lastCommittedWord),
               settings.permitsLearning([next.code, next.word], context: lastCommittedWord, bundleID: bundleID) {
                currentDisplayedCandidates.append(RimeCandidateItem(id: -1, text: next.word, comment: "联想"))
                currentRerankedIndexMap.append(-1)
            }
            if snap.pageNo == 0 { activeOriginalTop1 = currentDisplayedCandidates.first?.text ?? "" }
            if preeditOrPageChanged || currentHighlightedDisplayIndex >= currentDisplayedCandidates.count {
                currentHighlightedDisplayIndex = 0
            }

            let cursorBytes = displayPreedit.utf8.prefix(max(0, snap.cursorPos))
            let caretOffset = String(decoding: cursorBytes, as: UTF8.self).utf16.count
            client.setMarkedText(
                displayPreedit,
                selectionRange: NSRange(location: caretOffset, length: 0),
                replacementRange: replacementRange
            )
            refreshComposingHUD(client: client)
            let code = snap.preedit.replacingOccurrences(of: " ", with: "")
            let cfg = ConfigStore.shared.config
            if UserDefaults.standard.bool(forKey: "typeflow.aiPreview"), cfg.allowsAutomaticInput(in: client.bundleIdentifier()), cfg.useHostServer, !cfg.hostServerURL.isEmpty,
               (12...128).contains(code.count), code.allSatisfy({ $0.isASCII && $0.isLetter }),
               !LocalPrivacyRedactor.shouldDropEvent(fields: [code], bundleID: client.bundleIdentifier()) {
                preview?.task.cancel()
                let task = Task { @MainActor in
                    try await Task.sleep(nanoseconds: 600_000_000)
                    guard UserDefaults.standard.bool(forKey: "typeflow.aiPreview"), cfg == ConfigStore.shared.config,
                          !LocalPrivacyRedactor.shouldDropEvent(fields: [code], bundleID: client.bundleIdentifier()) else {
                        throw LLMError.sensitiveInput
                    }
                    return try await LLMClient.shared.streamTransform(input: code, action: .convert, config: cfg, bundleID: client.bundleIdentifier()) { _ in }
                }
                preview = (code, cfg, task)
            }
            return true
        }

        let willShowPredictions = justCommitted.map {
            !snap.isAsciiMode && NextWordPredictor.shouldShow(after: $0, config: ConfigStore.shared.config)
        } ?? false
        if wasComposingInRime {
            clearCompositionUI(client: client, clearMarkedText: result.committedText == nil, hideHUD: !willShowPredictions)
        }
        if let committed = justCommitted, willShowPredictions {
            showNextWordPredictions(after: committed, client: client)
        }

        return result.handled
    }

    private func rankCurrentPage(bundleID: String?) -> Bool {
        let settings = ConfigStore.shared.config
        let previous = lastCommittedWord
        let prevCtx = currentPrevContext
        let snap = lastRimeSnapshot
        let useHints = settings.enableLocalLearning && learningGeneration == settings.learningGeneration &&
            settings.permitsLearning([snap.preedit], context: prevCtx.isEmpty ? previous : prevCtx, bundleID: bundleID)
        let hints = sessionHints
        let category = MacAppCategory.classify(bundleID)
        let startNs = DispatchTime.now().uptimeNanoseconds
        let ranked = LocalCandidateReranker.shared.rerank(
            candidates: snap.candidates, code: snap.preedit, prevText: previous,
            personalized: useHints, recallLimit: snap.pageNo == 0 ? 2 : 0,
            permitsTerm: { settings.permitsLearning([$0], context: prevCtx.isEmpty ? previous : prevCtx, bundleID: bundleID) },
            sceneBoost: useHints ? { hints.boost(category: category, code: snap.preedit, word: $0) } : nil,
            prevContext: prevCtx,
            appCategory: category
        )
        currentDisplayedCandidates = ranked.items
        currentRerankedIndexMap = ranked.indexMap

        if MixedInputHelper.hasDeliberateMixedCase(snap.preedit) {
            let segments = MixedInputHelper.splitMixedSegments(snap.preedit)
            let literal = segments.map(\.text).joined()
            if !literal.isEmpty && !currentDisplayedCandidates.contains(where: { $0.text == literal }) {
                currentDisplayedCandidates.insert(RimeCandidateItem(id: -1, text: literal, comment: ""), at: 0)
                currentRerankedIndexMap.insert(-1, at: 0)
            }
        }

        let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        if useHints && !snap.preedit.isEmpty
            && !LocalPrivacyRedactor.shouldDropEvent(fields: [snap.preedit], contextHint: previous, bundleID: bundleID) {
            TypingMetricsStore.shared.recordCandidateGeneration(
                code: snap.preedit,
                prevText: previous,
                top1: currentDisplayedCandidates.first?.text ?? "",
                latencyMs: latencyMs,
                hadInitialsRecall: currentRerankedIndexMap.contains(-2)
            )
        }
        return useHints
    }

    private func commitPersonalSuggestion(at choice: Int, client: IMKTextInput & NSObjectProtocol) {
        guard currentDisplayedCandidates.indices.contains(choice) else { return }
        let committed = currentDisplayedCandidates[choice].text
        let codeUsed = activePreeditCode.replacingOccurrences(of: " ", with: "")
        let top1Used = activeOriginalTop1
        let rankUsed = displayedRank(choice)
        let prevUsed = lastCommittedWord
        let prevCtxUsed = currentPrevContext
        let bundleID = client.bundleIdentifier()
        let settings = ConfigStore.shared.config
        let isAscii = RimeEngine.shared.isAsciiMode(sessionID: rimeSessionID)
        let willShowPredictions = !isAscii && NextWordPredictor.shouldShow(after: committed, config: settings)

        RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
        clearCompositionUI(client: client, clearMarkedText: false, hideHUD: !willShowPredictions)
        client.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0))
        if client.bundleIdentifier() != Bundle.main.bundleIdentifier {
            Task { @MainActor in CompatibilityDiagnostics.shared.observe(commit: true) }
        }
        numericPunctuation.observe(committed)
        shadowBuffer = ""

        if !(settings.enableLocalLearning || settings.enableLearningUpload) || !settings.permitsLearning(
            [committed, codeUsed, top1Used], context: prevCtxUsed.isEmpty ? prevUsed : prevCtxUsed, bundleID: bundleID
        ) {
            lastCommittedWord = ""
            abandonedPreeditCode = ""
            recentCommittedWords.removeAll()
            misselectionTracker.reset()
            ConsecutivePhraseTracker.shared.resetChain()
            clearRecentTrimCommit()
            resetRetypeDrafts()
        } else {
            flushPendingTrimCommit(bundleID: bundleID)
            let correction = !codeUsed.isEmpty
                ? misselectionTracker.consumeCorrectionIfMatched(code: codeUsed, rightText: committed)
                : nil
            if let correction {
                let wrongWasLearned = LocalCandidateReranker.shared.isPinned(code: correction.code, text: correction.wrongText)
                    || LocalCandidateReranker.shared.suggestedPersonalTerms(
                        forCode: correction.code, prevText: correction.prevText, limit: 5
                    ).contains(correction.wrongText)
                TypingMetricsStore.shared.recordQuickDeleteRetype(wasLearned: wrongWasLearned)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            }
            if settings.enableLocalLearning && !LocalCandidateReranker.shared.isBlocked(code: codeUsed, text: committed) {
                sessionHints.record(category: MacAppCategory.classify(bundleID), code: codeUsed,
                                    word: committed, previous: prevUsed)
            }
            if !codeUsed.isEmpty {
                let isInitials = TypingMetricsStore.classifyMode(code: codeUsed, text: committed) == .initials
                let savedKeys = isInitials ? max(0, committed.count * 2 - codeUsed.count) : 0
                TypingMetricsStore.shared.recordCommit(
                    code: codeUsed,
                    text: committed,
                    rank: rankUsed,
                    wasRecalled: true,
                    wasLearned: true,
                    savedKeystrokes: savedKeys
                )
                misselectionTracker.recordCommit(code: codeUsed, text: committed, rank: rankUsed, prevText: prevUsed)
                if settings.enableLocalLearning {
                    let promoted = ConsecutivePhraseTracker.shared.recordCommit(code: codeUsed, text: committed)
                    for item in promoted {
                        LocalCandidateReranker.shared.registerSpeculativePhrase(code: item.code, text: item.phrase)
                    }
                }
            }
            lastCommittedWord = ShortLearning.word(committed, limit: 6) ? committed : ""
            appendRecentCommittedWord(committed)
            let now = ProcessInfo.processInfo.systemUptime
            if committed.count >= 2 && committed.count <= 4 && !codeUsed.isEmpty {
                recentCommitText = committed
                recentCommitCode = codeUsed
                recentCommitPrevText = prevUsed
                recentCommitTime = now
                recentCommitDeletedChars = 0
            } else {
                clearRecentTrimCommit()
            }
            Task { @MainActor in
                guard settings.learningGeneration == ConfigStore.shared.config.learningGeneration else { return }
                if let correction {
                    HostSyncClient.shared.recordMisselect(
                        code: correction.code,
                        wrongText: correction.wrongText,
                        rightText: correction.rightText,
                        wrongRank: correction.wrongRank,
                        rightRank: rankUsed,
                        prevText: correction.prevText,
                        bundleID: bundleID ?? ""
                    )
                }
                if !codeUsed.isEmpty {
                    HostSyncClient.shared.recordCommit(
                        code: codeUsed,
                        text: committed,
                        rank: rankUsed,
                        top1: top1Used,
                        prevText: prevUsed,
                        prevContext: prevCtxUsed,
                        bundleID: bundleID
                    )
                }
            }
            abandonedPreeditCode = ""
        }

        if willShowPredictions {
            showNextWordPredictions(after: committed, client: client)
        }
    }

    private func clearPredictions(hideHUD: Bool = false) {
        activePredictions = []
        predictionAnchor = ""
        if hideHUD {
            Task { @MainActor in FloatingCandidatePanel.shared.hide() }
        }
    }

    private func showNextWordPredictions(after anchor: String, client: IMKTextInput & NSObjectProtocol) {
        let settings = ConfigStore.shared.config
        guard NextWordPredictor.shouldShow(after: anchor, config: settings) else {
            clearPredictions(hideHUD: true)
            return
        }
        let bundleID = client.bundleIdentifier()
        let category = MacAppCategory.classify(bundleID)
        let predContext = currentPrevContext.isEmpty ? anchor : currentPrevContext
        let useHints = settings.enableLocalLearning && learningGeneration == settings.learningGeneration
            && settings.permitsLearning([anchor], context: predContext, bundleID: bundleID)
        let preds = NextWordPredictor.predict(
            after: predContext,
            reranker: LocalCandidateReranker.shared,
            personalized: useHints,
            sessionHints: useHints ? sessionHints : nil,
            category: category,
            limit: 5
        ).filter { settings.permitsLearning([$0], context: predContext, bundleID: bundleID) }

        guard !preds.isEmpty else {
            clearPredictions(hideHUD: true)
            return
        }
        activePredictions = preds
        predictionAnchor = anchor
        let rect = caretRect(for: client)
        let expectedAnchor = anchor
        let expectedPreds = preds
        Task { @MainActor [weak self, weak client] in
            guard self?.predictionAnchor == expectedAnchor, self?.activePredictions == expectedPreds,
                  ConfigStore.shared.config.enableNextWordPrediction else { return }
            let hud = FloatingCandidatePanel.shared
            hud.model.hasContextForControl = !expectedAnchor.isEmpty
            hud.model.isCandidatePinned = { _ in false }
            hud.model.onControlCandidate = { [weak self, weak client] idx, action in
                guard let self, let client,
                      ConfigStore.shared.config.enableNextWordPrediction,
                      self.predictionAnchor == expectedAnchor,
                      self.activePredictions == expectedPreds,
                      expectedPreds.indices.contains(idx) else { return }
                self.handleCandidateControl(
                    action: action,
                    code: "",
                    text: expectedPreds[idx],
                    isPrediction: true,
                    client: client
                )
            }
            hud.model.onSelectCandidate = { [weak self, weak client] idx in
                guard let self, let client,
                      ConfigStore.shared.config.enableNextWordPrediction,
                      self.predictionAnchor == expectedAnchor,
                      self.activePredictions == expectedPreds,
                      expectedPreds.indices.contains(idx) else { return }
                self.commitPredictedWord(expectedPreds[idx], client: client)
            }
            hud.show(
                state: .predictions(anchor: expectedAnchor, candidates: expectedPreds),
                near: rect,
                autoHideAfter: 4.0
            ) { [weak self] in
                guard let self, self.predictionAnchor == expectedAnchor else { return }
                self.clearPredictions()
            }
        }
    }

    private func commitPredictedWord(_ word: String, client: IMKTextInput & NSObjectProtocol) {
        let prev = predictionAnchor.isEmpty ? lastCommittedWord : predictionAnchor
        let prevCtx = currentPrevContext
        let settings = ConfigStore.shared.config
        let bundleID = client.bundleIdentifier()
        let willChain = NextWordPredictor.shouldShow(after: word, config: settings)
        clearPredictions(hideHUD: !willChain)

        client.insertText(word, replacementRange: NSRange(location: NSNotFound, length: 0))
        numericPunctuation.observe(word)
        shadowBuffer = ""
        clearRecentTrimCommit()
        resetRetypeDrafts()

        if (settings.enableLocalLearning || settings.enableLearningUpload)
            && settings.permitsLearning([word], context: prevCtx.isEmpty ? prev : prevCtx, bundleID: bundleID) {
            if settings.enableLocalLearning && !prev.isEmpty {
                LocalCandidateReranker.shared.recordLocalCommit(
                    code: "",
                    text: word,
                    rank: 1,
                    prevText: prev,
                    prevContext: prevCtx,
                    category: MacAppCategory.classify(bundleID)
                )
            }
            TypingMetricsStore.shared.recordCommit(
                code: "",
                text: word,
                rank: 1,
                wasRecalled: true,
                wasLearned: false,
                savedKeystrokes: word.count * 2
            )
            lastCommittedWord = ShortLearning.word(word, limit: 6) ? word : ""
            appendRecentCommittedWord(word)
        } else {
            lastCommittedWord = ""
            recentCommittedWords.removeAll()
            misselectionTracker.reset()
            ConsecutivePhraseTracker.shared.resetChain()
        }

        if willChain {
            showNextWordPredictions(after: word, client: client)
        }
    }

    private func removingBlockedCandidate(from text: String) -> String {
        let reranker = LocalCandidateReranker.shared
        if reranker.isBlocked(code: activePreeditCode, text: text) {
            return ""
        }
        for item in lastRimeSnapshot.candidates where text.hasPrefix(item.text)
            && reranker.isBlocked(code: activePreeditCode, text: item.text) {
            let suffix = text.dropFirst(item.text.count)
            if suffix.unicodeScalars.allSatisfy(CharacterSet.punctuationCharacters.contains) {
                return String(suffix)
            }
        }
        return text
    }

    private func clearRecentTrimCommit() {
        recentCommitText = ""
        recentCommitCode = ""
        recentCommitPrevText = ""
        recentCommitTime = 0
        recentCommitDeletedChars = 0
    }

    private func flushPendingTrimCommit(bundleID: String?) {
        defer { clearRecentTrimCommit() }
        guard recentCommitDeletedChars > 0,
              recentCommitText.count >= 2,
              recentCommitDeletedChars < recentCommitText.count else {
            return
        }
        let keptCount = recentCommitText.count - recentCommitDeletedChars
        let keptText = String(recentCommitText.prefix(keptCount))
        let origCode = recentCommitCode
        let origText = recentCommitText
        let delCount = recentCommitDeletedChars
        let prev = recentCommitPrevText
        lastCommittedWord = keptText
        let generation = ConfigStore.shared.config.learningGeneration
        Task { @MainActor in
            guard generation == ConfigStore.shared.config.learningGeneration else { return }
            HostSyncClient.shared.recordTrimCommit(
                originalCode: origCode,
                originalText: origText,
                keptText: keptText,
                deletedCount: delCount,
                prevText: prev,
                bundleID: bundleID
            )
        }
    }

    private func handleCandidateControl(
        action: CandidateControlAction,
        code: String,
        text: String,
        isPrediction: Bool,
        client: IMKTextInput & NSObjectProtocol
    ) {
        let bundleID = client.bundleIdentifier() ?? ""
        let prev = isPrediction
            ? predictionAnchor
            : (lastCommittedWord.isEmpty ? currentPrevContext : lastCommittedWord)
        guard !text.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(
                  fields: [code, text, prev], contextHint: prev, bundleID: bundleID.isEmpty ? nil : bundleID
              ) else { return }

        let reranker = LocalCandidateReranker.shared
        let op: String
        var sendCode = code
        var sendPrev = ""

        switch action {
        case .pin:
            guard !code.isEmpty else { return }
            reranker.pinLocal(code: code, text: text)
            op = "pin"
        case .unpin:
            guard !code.isEmpty else { return }
            reranker.unpinLocal(code: code)
            op = "unpin"
        case .demote:
            guard !code.isEmpty else { return }
            reranker.demoteLocal(code: code, text: text)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            op = "demote"
        case .resetDefault:
            reranker.resetLocal(code: code, text: text)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            op = "reset"
        case .blockContext:
            guard !prev.isEmpty else { return }
            reranker.blockLocalContext(prevText: prev, text: text)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            op = "block_context"
            sendCode = ""
            sendPrev = prev
        case .blockCode:
            guard !code.isEmpty else { return }
            reranker.resetLocal(code: code, text: text)
            reranker.demoteLocal(code: code, text: text)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            op = "block"
        case .blockWord:
            reranker.blockLocalTerm(text)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
            op = "block"
            sendCode = ""
        }

        if isPrediction {
            showNextWordPredictions(after: predictionAnchor, client: client)
        } else {
            refreshFilteredCandidates(client: client)
        }

        let settings = ConfigStore.shared.config
        Task { @MainActor in
            guard settings.learningGeneration == ConfigStore.shared.config.learningGeneration else { return }
            HostSyncClient.shared.sendControl(
                op: op,
                code: sendCode,
                text: text,
                prevText: sendPrev,
                bundleID: bundleID
            )
        }
    }

    private func refreshComposingHUD(client: IMKTextInput & NSObjectProtocol) {
        let snap = lastRimeSnapshot
        let displayPreedit = snap.preedit.isEmpty ? snap.commitTextPreview : snap.preedit
        let rect = caretRect(for: client)
        let displayItems = currentDisplayedCandidates
        let idxMap = currentRerankedIndexMap
        let highlighted = min(max(0, currentHighlightedDisplayIndex), max(0, displayItems.count - 1))
        let hasContext = !lastCommittedWord.isEmpty || !currentPrevContext.isEmpty
        Task { @MainActor [weak self, weak client] in
            let hud = FloatingCandidatePanel.shared
            if client?.bundleIdentifier() != Bundle.main.bundleIdentifier {
                CompatibilityDiagnostics.shared.observe(panel: true, caret: rect != .zero)
            }
            hud.model.hasContextForControl = hasContext
            hud.model.isCandidatePinned = { displayIdx in
                guard displayItems.indices.contains(displayIdx) else { return false }
                return LocalCandidateReranker.shared.isPinned(code: snap.preedit, text: displayItems[displayIdx].text)
            }
            hud.model.onControlCandidate = { displayIdx, action in
                guard let self, let client, self.rimeSessionID != 0, self.wasComposingInRime,
                      self.lastRimeSnapshot == snap, self.currentRerankedIndexMap == idxMap,
                      displayItems.indices.contains(displayIdx)
                else { return }
                self.handleCandidateControl(
                    action: action,
                    code: snap.preedit,
                    text: displayItems[displayIdx].text,
                    isPrediction: false,
                    client: client
                )
            }
            hud.model.onSelectCandidate = { displayIdx in
                guard let self, let client, self.rimeSessionID != 0, self.wasComposingInRime,
                      self.lastRimeSnapshot == snap, self.currentRerankedIndexMap == idxMap,
                      LocalPrivacyRedactor.inputPolicy(bundleID: client.bundleIdentifier()) != .blocked,
                      idxMap.indices.contains(displayIdx)
                else { return }
                if LocalCandidateReranker.shared.isBlocked(code: snap.preedit, text: displayItems[displayIdx].text) {
                    self.refreshFilteredCandidates(client: client)
                    return
                }
                let origIdx = idxMap[displayIdx]
                if origIdx == -1, displayItems.indices.contains(displayIdx) {
                    let text = displayItems[displayIdx].text
                    self.flushRimeCompositionIfNeeded(client: client, commit: false)
                    self.clearCompositionUI(client: client, clearMarkedText: false)
                    self.shadowBuffer = ""
                    client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                    return
                }
                if origIdx == -2, displayItems.indices.contains(displayIdx) {
                    self.commitPersonalSuggestion(at: displayIdx, client: client)
                    return
                }
                self.updateRimePrivacy(client)
                self.pendingSelectedRank = self.displayedRank(displayIdx)
                let selRes = RimeEngine.shared.selectCandidate(index: origIdx, sessionID: self.rimeSessionID)
                _ = self.applyRimeKeyResult(selRes, client: client)
            }
            hud.show(
                state: .composing(
                    preedit: displayPreedit,
                    candidates: displayItems,
                    highlightedIndex: highlighted,
                    pageNo: snap.pageNo,
                    isLastPage: snap.isLastPage,
                    isAsciiMode: snap.isAsciiMode
                ),
                near: rect,
                autoHideAfter: nil
            )
        }
    }

    private func handleFlagsChanged(_ event: NSEvent, client: IMKTextInput & NSObjectProtocol) -> Bool {
        let config = ConfigStore.shared.config
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if event.keyCode == 57 && flags.isEmpty && (config.enableCapsLockTrigger || config.enableCapsLockDoubleTap) {
            rightShiftDownAlone = false
            leftShiftDownAlone = false
            lastRightShiftTapTime = 0
            let now = ProcessInfo.processInfo.systemUptime
            let second = lastCapsTap.map { now - $0 <= doubleTapThreshold } ?? false
            cancelPendingTriggers()
            if second && config.enableCapsLockDoubleTap {
                triggerTransform(action: .polish, client: client)
            } else if config.enableCapsLockDoubleTap {
                lastCapsTap = now
                if config.enableCapsLockTrigger {
                    let selection = client.selectedRange()
                    let delay = doubleTapThreshold
                    capsTask = Task { @MainActor [weak self, weak client] in
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        guard let self, let client, self.lastClient === client, client.selectedRange() == selection,
                              ConfigStore.shared.config == config else { return }
                        self.lastCapsTap = nil
                        self.triggerTransform(action: .convert, client: client)
                    }
                }
            } else {
                triggerTransform(action: .convert, client: client)
            }
            return false
        }
        cancelPendingTriggers()

        // KeyCode 56 is Left Shift -> single tap toggles CN/En mode in local Rime (or commits raw code if composing)
        if event.keyCode == 56 && config.enableLocalRime && RimeEngine.shared.isAvailable {
            rightShiftDownAlone = false
            if flags == [.shift] {
                leftShiftDownAlone = true
            } else if flags.isEmpty && leftShiftDownAlone {
                leftShiftDownAlone = false
                resetTypingContext()
                capitalizedWord.reset()
                rimeSessionID = RimeEngine.shared.ensureSession(rimeSessionID)
                if rimeSessionID != 0 {
                    if wasComposingInRime {
                        commitRawComposition(rawCompositionCode(), client: client)
                    }
                    let currentAscii = RimeEngine.shared.isAsciiMode(sessionID: rimeSessionID)
                    let newAscii = !currentAscii
                    RimeEngine.shared.setAsciiMode(newAscii, sessionID: rimeSessionID)
                    if let id = client.bundleIdentifier() { UserDefaults.standard.set(newAscii, forKey: "typeflow.ascii." + id) }
                    let rect = caretRect(for: client)
                    Task { @MainActor in
                        InputModeStatusBar.shared.update(isAsciiMode: newAscii)
                        FloatingCandidatePanel.shared.show(
                            state: .modeIndicator(isAsciiMode: newAscii),
                            near: rect,
                            autoHideAfter: 0.85
                        )
                    }
                }
            } else {
                leftShiftDownAlone = false
            }
            return false
        }

        // KeyCode 60 is Right Shift on macOS
        if event.keyCode == 60 {
            leftShiftDownAlone = false
            guard config.enableDoubleTapRightShift else { return false }
            if flags == [.shift] {
                rightShiftDownAlone = true
            } else if flags.isEmpty && rightShiftDownAlone {
                rightShiftDownAlone = false
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastRightShiftTapTime <= doubleTapThreshold {
                    lastRightShiftTapTime = 0
                    resetTypingContext()
                    capitalizedWord.reset()
                    triggerTransform(action: .convert, client: client)
                } else {
                    lastRightShiftTapTime = now
                }
            } else {
                rightShiftDownAlone = false
            }
        } else {
            rightShiftDownAlone = false
            leftShiftDownAlone = false
        }
        return false
    }

    private func handleActiveSessionKey(
        _ event: NSEvent,
        session: ActiveReplacementSession,
        client: IMKTextInput & NSObjectProtocol
    ) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Esc -> Revert to original raw text
        if event.keyCode == 53 && flags.isEmpty {
            revertSession(session, client: client)
            return true
        }

        // Return -> Confirm current candidate and close HUD
        if (event.keyCode == 36 || event.keyCode == 76) && flags.isEmpty {
            dismissActiveSession()
            return true
        }

        // Multi-candidate selection via 1..4 or Up/Down arrows
        if session.candidates.count > 1 && flags.isEmpty {
            if let chars = event.charactersIgnoringModifiers,
               let digit = Int(chars),
               digit >= 1 && digit <= session.candidates.count {
                switchCandidate(to: digit - 1, client: client)
                return true
            }

            if event.keyCode == 125 { // Down arrow
                let next = (session.selectedIndex + 1) % session.candidates.count
                switchCandidate(to: next, client: client)
                return true
            }

            if event.keyCode == 126 { // Up arrow
                let prev = (session.selectedIndex - 1 + session.candidates.count) % session.candidates.count
                switchCandidate(to: prev, client: client)
                return true
            }
        }

        return false
    }

    private func cancelPendingTriggers() {
        automaticTask?.cancel()
        automaticTask = nil
        capsTask?.cancel()
        capsTask = nil
        lastCapsTap = nil
    }

    private func observePassthrough(_ event: NSEvent, client: IMKTextInput & NSObjectProtocol) {
        guard !LocalPrivacyRedactor.isSensitiveApp(bundleID: client.bundleIdentifier()) else { return }
        let prior = shadowBuffer
        updateShadowBuffer(with: event)
        let config = ConfigStore.shared.config
        guard config.enableAutoPauseTrigger || config.enableAutoBoundaryTrigger,
              !wasComposingInRime, !literalAddress, calculatorInput == nil,
              config.allowsAutomaticInput(in: client.bundleIdentifier()),
              event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
              let chars = event.characters, chars.count == 1 else { return }
        let enter = [36, 76].contains(event.keyCode) && !event.modifierFlags.contains(.shift)
        let boundary = enter || ".,!?;，。！？；".contains(chars)
        if boundary { shadowBuffer = "" }
        guard boundary ? config.enableAutoBoundaryTrigger : config.enableAutoPauseTrigger && chars.first?.isLetter == true else { return }
        let input = boundary ? prior : shadowBuffer
        let suffix = boundary ? (enter ? "\n" : chars) : ""
        let original = input + suffix
        guard AutomaticConversion.recognizes(input, protectedTerms: config.protectedTerms),
              !LocalPrivacyRedactor.shouldDropEvent(fields: [input], bundleID: client.bundleIdentifier()) else { return }
        guard let range = AutomaticConversion.replacementRange(selection: client.selectedRange(), prior: prior,
                                                                original: original) else { return }
        let bundle = client.bundleIdentifier()
        automaticTask = Task { @MainActor [weak self, weak client] in
            do { try await Task.sleep(for: .milliseconds(boundary ? 40 : config.autoPauseDelayMs)) } catch { return }
            guard let self, let client, self.lastClient === client, bundle == client.bundleIdentifier(),
                  !self.wasComposingInRime, self.inFlightTask == nil, ConfigStore.shared.config == config,
                  Self.matches(client, range: range, original: original) else { return }
            let segment = GrabbedSegment(text: original, startLocation: range.location,
                                         originalUTF16Length: range.length, originalCharCount: original.count)
            self.triggerTransform(action: .convert, client: client, automatic: (segment, input, suffix))
        }
    }

    private static func matches(_ client: IMKTextInput & NSObjectProtocol, range: NSRange, original: String) -> Bool {
        !LocalPrivacyRedactor.isSecureInputActive()
            && client.selectedRange() == NSRange(location: NSMaxRange(range), length: 0)
            && client.attributedSubstring(from: range)?.string == original
    }

    private func updateShadowBuffer(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control])

        // Command or Control shortcuts invalidate continuous typing buffer
        if flags.contains(.command) || flags.contains(.control) {
            shadowBuffer = ""
            return
        }

        switch event.keyCode {
        case 51: // Backspace
            if flags.contains(.option) {
                // Option+Backspace deletes last word
                while shadowBuffer.last == " " { shadowBuffer.removeLast() }
                while let last = shadowBuffer.last, last != " " { shadowBuffer.removeLast() }
            } else if !shadowBuffer.isEmpty {
                shadowBuffer.removeLast()
            }
        case 36, 76, 48, 53, 123, 124, 125, 126, 115, 119, 116, 121:
            // Return, Tab, Esc, Arrows, Home, End, PageUp, PageDown
            shadowBuffer = ""
        default:
            guard !flags.contains(.option), let chars = event.characters, !chars.isEmpty else {
                return
            }
            for scalar in chars.unicodeScalars {
                if scalar.value >= 0x20 && scalar.value != 0x7F {
                    shadowBuffer.append(Character(scalar))
                }
            }
            if shadowBuffer.count > 300 {
                shadowBuffer = String(shadowBuffer.suffix(300))
            }
        }
    }

    // MARK: - Grabbing & Transforming

    private func triggerTransform(action: TransformAction, client: IMKTextInput & NSObjectProtocol,
                                  automatic: (segment: GrabbedSegment, input: String, suffix: String)? = nil) {
        let trigger = ProcessInfo.processInfo.systemUptime
        let bundleID = client.bundleIdentifier()
        inFlightTask?.cancel()
        finishFeedback()

        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [], bundleID: client.bundleIdentifier()) else { return }

        // If user invokes AI Convert while composing in local Rime, rescue the current raw preedit directly!
        if action == .convert && wasComposingInRime && rimeSessionID != 0 {
            let snap = RimeEngine.shared.snapshot(sessionID: rimeSessionID)
            let rawCode = snap.preedit.replacingOccurrences(of: " ", with: "")
            RimeEngine.shared.clearComposition(sessionID: rimeSessionID)
            wasComposingInRime = false
            if !rawCode.isEmpty {
                client.insertText(rawCode, replacementRange: NSRange(location: NSNotFound, length: 0))
                shadowBuffer = rawCode
            } else {
                client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }

        guard let segment = automatic?.segment ?? grabSegment(for: action, client: client) else {
            let rect = caretRect(for: client)
            Task { @MainActor in
                FloatingCandidatePanel.shared.show(
                    state: .error(message: "未检测到可转换的文本，请先输入或选中内容"),
                    near: rect,
                    autoHideAfter: 2.0
                )
            }
            return
        }

        let config = ConfigStore.shared.config
        let rect = caretRect(for: client)

        Task { @MainActor in
            FloatingCandidatePanel.shared.show(
                state: .loading(action: action, preview: ""),
                near: rect,
                autoHideAfter: nil
            )
        }

        let reusable = automatic == nil && action == .convert && preview?.code == segment.text && preview?.config == config ? preview?.task : nil
        if reusable == nil { preview?.task.cancel() }
        preview = nil
        inFlightTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: LLMStreamResult
                if let reusable {
                    result = try await reusable.value
                } else {
                    result = try await LLMClient.shared.streamTransform(
                        input: automatic?.input ?? segment.text,
                        action: action,
                        config: config, bundleID: bundleID, trigger: trigger
                    ) { partials in
                        let primary = partials.first ?? ""
                        Task { @MainActor in
                            FloatingCandidatePanel.shared.show(
                                state: .loading(action: action, preview: primary),
                                near: rect,
                                autoHideAfter: nil
                            )
                        }
                    }

                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled, self.lastClient === client else { return }
                    var displayResult = result
                    if let automatic, let start = segment.startLocation {
                        let range = NSRange(location: start, length: segment.originalUTF16Length)
                        guard ConfigStore.shared.config == config, client.bundleIdentifier() == bundleID,
                              Self.matches(client, range: range, original: segment.text) else {
                            self.cancelInFlight()
                            return
                        }
                        displayResult = LLMStreamResult(candidates: result.candidates.map { $0 + automatic.suffix },
                            ttftMs: result.ttftMs, totalMs: result.totalMs, requestID: result.requestID, timing: result.timing)
                    }
                    self.applyTransformResult(
                        displayResult,
                        action: action,
                        segment: segment, config: config, bundleID: bundleID,
                        cursorRect: rect,
                        client: client
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.inFlightTask = nil
                    FloatingCandidatePanel.shared.show(
                        state: .error(message: error.localizedDescription),
                        near: rect,
                        autoHideAfter: 3.5
                    )
                }
            }
        }
    }

    private func grabSegment(for action: TransformAction, client: IMKTextInput & NSObjectProtocol) -> GrabbedSegment? {
        let sel = client.selectedRange()

        // Strategy A: Explicit selection takes top priority
        if sel.location != NSNotFound && sel.length > 0 {
            if let selected = client.attributedSubstring(from: sel)?.string,
               !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return GrabbedSegment(
                    text: selected,
                    startLocation: sel.location,
                    originalUTF16Length: sel.length,
                    originalCharCount: selected.count
                )
            }
        }

        // Strategy B: Read context before cursor via IMKTextInput
        if sel.location != NSNotFound && sel.location > 0 {
            let lookback = min(sel.location, 240)
            let range = NSRange(location: sel.location - lookback, length: lookback)
            if let beforeText = client.attributedSubstring(from: range)?.string, !beforeText.isEmpty {
                let extracted = extractTailSegment(from: beforeText, action: action)
                if !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let utf16Len = (extracted as NSString).length
                    return GrabbedSegment(
                        text: extracted,
                        startLocation: sel.location - utf16Len,
                        originalUTF16Length: utf16Len,
                        originalCharCount: extracted.count
                    )
                }
            }
        }

        // Strategy C: Fallback to ShadowBuffer (e.g., Terminal / Electron apps)
        let fallback = shadowBuffer.trimmingCharacters(in: .newlines)
        if !fallback.trimmingCharacters(in: .whitespaces).isEmpty {
            let utf16Len = (fallback as NSString).length
            let startLoc: Int? = (sel.location != NSNotFound && sel.location >= utf16Len)
                ? (sel.location - utf16Len)
                : nil
            return GrabbedSegment(
                text: fallback,
                startLocation: startLoc,
                originalUTF16Length: utf16Len,
                originalCharCount: fallback.count
            )
        }

        return nil
    }

    private func extractTailSegment(from beforeText: String, action: TransformAction) -> String {
        // 1. Cut at the last newline
        let lineTail: String
        if let newlineIdx = beforeText.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            lineTail = String(beforeText[beforeText.index(after: newlineIdx)...])
        } else {
            lineTail = beforeText
        }

        // 2. If ShadowBuffer matches the tail, prefer exact shadowBuffer slice
        if !shadowBuffer.isEmpty && lineTail.hasSuffix(shadowBuffer) {
            return shadowBuffer
        }

        // 3. For Convert mode, if there is already Chinese before the newly typed Latin/Pinyin, grab only the Latin tail
        if action == .convert {
            if let lastCJKIndex = lineTail.lastIndex(where: { isCJKOrChinesePunctuation($0) }) {
                let afterCJK = String(lineTail[lineTail.index(after: lastCJKIndex)...])
                if !afterCJK.trimmingCharacters(in: .whitespaces).isEmpty {
                    return afterCJK
                }
            }
        }

        return lineTail
    }

    private func isCJKOrChinesePunctuation(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        return false
    }

    // MARK: - Applying, Switching, and Reverting

    @MainActor
    private func applyTransformResult(
        _ result: LLMStreamResult,
        action: TransformAction,
        segment: GrabbedSegment, config: TypeFlowConfig, bundleID: String?,
        cursorRect: NSRect,
        client: IMKTextInput & NSObjectProtocol
    ) {
        inFlightTask = nil
        guard let primary = result.candidates.first else { return }

        replaceTextInClient(
            client,
            baseLocation: segment.startLocation,
            oldUTF16Length: segment.originalUTF16Length,
            oldCharCount: segment.originalCharCount,
            newText: primary
        )

        shadowBuffer = ""

        let session = ActiveReplacementSession(
            action: action,
            originalText: segment.text,
            candidates: result.candidates,
            selectedIndex: 0,
            baseLocation: segment.startLocation,
            currentUTF16Length: (primary as NSString).length,
            currentCharCount: primary.count,
            cursorRect: cursorRect,
            result: result, config: config, bundleID: bundleID,
            committedAt: ProcessInfo.processInfo.systemUptime, latencyMs: result.totalMs
        )
        activeSession = session

        let hud = FloatingCandidatePanel.shared
        hud.model.onSelectCandidate = { [weak self, weak client] idx in
            guard let self, let client else { return }
            self.switchCandidate(to: idx, client: client)
        }
        hud.model.onRevert = { [weak self, weak client] in
            guard let self, let client, let current = self.activeSession else { return }
            self.revertSession(current, client: client)
        }

        let hideAfter = ConfigStore.shared.config.candidateAutoHideSeconds
        hud.show(
            state: .ready(
                action: action,
                candidates: result.candidates,
                selectedIndex: 0,
                latencyMs: result.totalMs
            ),
            near: cursorRect,
            autoHideAfter: hideAfter
        ) { [weak self] in
            guard self?.activeSession?.id == session.id else { return }
            self?.finishFeedback()
        }
    }

    private func switchCandidate(to index: Int, client: IMKTextInput & NSObjectProtocol) {
        guard var session = activeSession,
              index >= 0 && index < session.candidates.count,
              index != session.selectedIndex else {
            return
        }

        let chosen = session.candidates[index]
        replaceTextInClient(
            client,
            baseLocation: session.baseLocation,
            oldUTF16Length: session.currentUTF16Length,
            oldCharCount: session.currentCharCount,
            newText: chosen
        )

        session.selectedIndex = index
        session.currentUTF16Length = (chosen as NSString).length
        session.currentCharCount = chosen.count
        activeSession = session

        let hideAfter = ConfigStore.shared.config.candidateAutoHideSeconds
        Task { @MainActor in
            guard self.activeSession?.id == session.id, self.activeSession?.selectedIndex == index else { return }
            FloatingCandidatePanel.shared.show(
                state: .ready(
                    action: session.action,
                    candidates: session.candidates,
                    selectedIndex: index,
                    latencyMs: session.latencyMs
                ),
                near: session.cursorRect,
                autoHideAfter: hideAfter
            ) { [weak self] in
                guard self?.activeSession?.id == session.id else { return }
                self?.finishFeedback()
            }
        }
    }

    private func revertSession(_ session: ActiveReplacementSession, client: IMKTextInput & NSObjectProtocol) {
        replaceTextInClient(
            client,
            baseLocation: session.baseLocation,
            oldUTF16Length: session.currentUTF16Length,
            oldCharCount: session.currentCharCount,
            newText: session.originalText
        )
        shadowBuffer = session.originalText
        finishFeedback(reverted: true)
        dismissActiveSession()
    }

    private func finishFeedback(reverted: Bool = false) {
        guard let session = activeSession else { return }
        activeSession = nil
        guard session.result.requestID != nil else { return }
        Task { @MainActor in
            await HostSyncClient.shared.sendFeedback(result: session.result, original: session.originalText,
                index: session.selectedIndex, reverted: reverted,
                committedAt: session.committedAt, bundleID: session.bundleID, config: session.config)
        }
    }

    private func dismissActiveSession() {
        finishFeedback()
        Task { @MainActor in
            FloatingCandidatePanel.shared.hide()
        }
    }

    private func cancelInFlight() {
        inFlightTask?.cancel()
        inFlightTask = nil
        Task { @MainActor in
            FloatingCandidatePanel.shared.hide()
        }
    }

    private func replaceTextInClient(
        _ client: IMKTextInput & NSObjectProtocol,
        baseLocation: Int?,
        oldUTF16Length: Int,
        oldCharCount: Int,
        newText: String
    ) {
        if let baseLocation {
            let range = NSRange(location: baseLocation, length: oldUTF16Length)
            client.insertText(newText, replacementRange: range)
        } else {
            // Fallback for terminals / clients without replacementRange support
            sendBackspaces(count: oldCharCount)
            client.insertText(newText, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    private func sendBackspaces(count: Int) {
        guard count > 0, let source = CGEventSource(stateID: .hidSystemState) else { return }
        for _ in 0..<count {
            let down = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }

    private func sendLeftArrow() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: source, virtualKey: 123, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 123, keyDown: false)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private func caretRect(for client: IMKTextInput & NSObjectProtocol) -> NSRect {
        // 1. Primary macOS IMK API (best compatibility across AppKit, Electron/Chromium, browsers, terminals)
        var lineHeightRect = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineHeightRect)
        if isValidCaretRect(lineHeightRect) {
            return lineHeightRect
        }

        // 2. Fallback: firstRect for marked range or selected range
        var actualRange = NSRange(location: NSNotFound, length: 0)
        let marked = client.markedRange()
        let sel = client.selectedRange()
        let queryLocation: Int
        if marked.location != NSNotFound {
            queryLocation = marked.location
        } else if sel.location != NSNotFound {
            queryLocation = sel.location
        } else {
            queryLocation = 0
        }
        let first = client.firstRect(
            forCharacterRange: NSRange(location: queryLocation, length: 0),
            actualRange: &actualRange
        )
        if isValidCaretRect(first) {
            return first
        }

        return .zero
    }

    private func isValidCaretRect(_ rect: NSRect) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return false
        }
        // Many clients return (0, 0, 0, lineHeight) when caret position is unavailable
        if abs(rect.origin.x) < 1 && abs(rect.origin.y) < 1 {
            return false
        }
        return NSScreen.screens.contains { $0.frame.insetBy(dx: -120, dy: -120).contains(rect.origin) }
    }

    // MARK: - System Input Source Menu

    public override func menu() -> NSMenu! {
        let menu = NSMenu(title: "TypeFlow")
        let config = ConfigStore.shared.config

        let rimeStatusTitle = RimeEngine.shared.isAvailable
            ? "本地引擎：Rime 已就绪（\(config.pinyinScheme.shortTitle)）"
            : "本地引擎：未加载 librime"
        let rimeHeader = NSMenuItem(title: rimeStatusTitle, action: nil, keyEquivalent: "")
        rimeHeader.isEnabled = false
        menu.addItem(rimeHeader)

        let syncItem = NSMenuItem(title: "立即同步跨端词库", action: #selector(syncLexiconFromMenu(_:)), keyEquivalent: "")
        syncItem.target = self
        menu.addItem(syncItem)

        let redeployItem = NSMenuItem(title: "重新部署本地 Rime 词库", action: #selector(redeployRimeFromMenu(_:)), keyEquivalent: "")
        redeployItem.target = self
        menu.addItem(redeployItem)

        menu.addItem(.separator())

        if config.useHostServer {
            MainActor.assumeIsolated { menu.addItem(HostProfileMenu.shared.item()) }
        } else {
            let header = NSMenuItem(title: "当前模型：\(config.activeProfile.name)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let profilesMenu = NSMenu(title: "切换模型")
            for profile in config.profiles {
                let item = NSMenuItem(title: profile.name, action: #selector(selectProfileFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = profile.id
                item.state = (profile.id == config.activeProfileID) ? .on : .off
                profilesMenu.addItem(item)
            }
            let switchItem = NSMenuItem(title: "切换模型配置", action: nil, keyEquivalent: "")
            switchItem.submenu = profilesMenu
            menu.addItem(switchItem)

        }

        menu.addItem(.separator())

        let periodItem = NSMenuItem(
            title: "禁止句尾自动加句号",
            action: #selector(toggleSuppressPeriod(_:)),
            keyEquivalent: ""
        )
        periodItem.target = self
        periodItem.state = config.suppressTrailingPeriod ? .on : .off
        menu.addItem(periodItem)

        let punctuationItem = NSMenuItem(title: "程序员标点模式", action: #selector(toggleProgrammerPunctuation(_:)), keyEquivalent: "")
        punctuationItem.target = self
        punctuationItem.state = config.enableProgrammerPunctuation ? .on : .off
        menu.addItem(punctuationItem)

        let prefsItem = NSMenuItem(title: "偏好设置与测试台…", action: #selector(openPreferences(_:)), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        return menu
    }

    @objc private func selectProfileFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            ConfigStore.shared.selectProfile(id: id)
        }
    }

    @objc private func toggleSuppressPeriod(_ sender: NSMenuItem) {
        ConfigStore.shared.config.suppressTrailingPeriod.toggle()
    }

    @objc private func toggleProgrammerPunctuation(_ sender: NSMenuItem) {
        ConfigStore.shared.config.enableProgrammerPunctuation.toggle()
        sender.state = ConfigStore.shared.config.enableProgrammerPunctuation ? .on : .off
    }

    @objc private func syncLexiconFromMenu(_ sender: Any?) {
        let cfg = ConfigStore.shared.config
        Task { @MainActor in
            await HostSyncClient.shared.syncNow(config: cfg)
        }
    }

    @objc private func redeployRimeFromMenu(_ sender: Any?) {
        Task.detached(priority: .utility) {
            _ = RimeEngine.shared.redeploy()
        }
    }

    @objc private func openPreferences(_ sender: Any?) {
        Task { @MainActor in
            PreferencesWindowController.shared.show()
        }
    }
}
