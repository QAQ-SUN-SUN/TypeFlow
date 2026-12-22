import AudioToolbox
import UIKit

enum KeySoundKind {
    case letter
    case delete
    case modifier
}

private final class AudibleInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// 100% UIKit high-frequency keyboard extension controller (no SwiftUI hosting overhead).
/// Runs pinyin lookup on a dedicated serial background queue and caches document context
/// so rapid two-thumb typing never blocks the main thread on XPC or view diffing.
final class KeyboardViewController: UIInputViewController {
    private let rootView = KeyboardRootView()
    private var heightConstraint: NSLayoutConstraint?

    // Dedicated background queues for zero-hitch local pinyin lookup and audio clicks
    // Shared across controller instances so a previous dismissal cannot race a new scope load.
    private static let lookupQueue = DispatchQueue(label: "com.typeflow.ios.pinyin", qos: .userInitiated)
    private var pinyinQueue: DispatchQueue { Self.lookupQueue }
    private var storesReady = false
    private var sessionGeneration: UInt64 = 0
    private var startupTask: Task<Void, Never>?
    private var hasAppeared = false
    private let audioQueue = DispatchQueue(label: "com.typeflow.ios.audio", qos: .userInteractive)
    private var queryGeneration: UInt64 = 0
    private var predictionGeneration: UInt64 = 0
    private var nextWordPredictions: [String] = []

    // Session adaptive learning trackers
    private let misselectionTracker = MisselectionTracker()
    private var field = KeyboardFieldPolicy()
    private var needsFirstKeyCheck = true
    private var suppressNextTextDidChangeResetUntil: TimeInterval = 0

    // Pre-warmed haptic engines (never re-instantiated per keystroke)
    private let lightFeedback = UIImpactFeedbackGenerator(style: .light)
    private let mediumFeedback = UIImpactFeedbackGenerator(style: .medium)

    // Keyboard state
    private var barState: KeyboardBarState = .idle
    private var previewEnabled = false
    private var isShifted = false
    private var isCapsLocked = false
    private var keyboardPage: KeyboardPage = .letters
    private var isChineseMode: Bool { field.isChinese }
    private var layoutMode: KeyboardLayoutMode = .qwerty26
    private var composingRaw = ""
    private var lastSegmentedDisplay = ""
    private var lastSegmentedRaw = ""
    private var lastResolvedComposingRaw = ""
    private var lastResolvedT9Syllable: String?
    private var inlineDocumentPinyin = ""
    private var inlineDocumentID: UUID?
    private var confirmedLetters: ConfirmedLetterBoundary?
    private var cachedPrevCJKContext = ""
    private var lastDirectInsertedChar: Character?
    private var t9Syllables: [String] = []
    private var selectedT9Syllable: String?
    private var lastShiftTapTime: TimeInterval = 0

    // AI & Feedback tracking
    private var originalText = ""
    private var currentInsertedLength = 0
    private var activeTask: Task<Void, Never>?
    private var transformGeneration: UInt64 = 0
    private var previewDocument: UUID?
    private var preview: (text: String, config: TypeFlowConfig, task: Task<HostStreamResult, Error>)?
    private var autoPauseTask: Task<Void, Never>?
    private var activeAIResult: HostStreamResult?
    private var activeAISelectedIndex = 0
    private var feedbackSentForCurrentAI = false

    private var returnKeyTitle = "换行"
    private var returnKeyProminent = false
    private var englishWordBuffer = ""
    private var englishDocument: UUID?
    private var autoSpace: (document: UUID, suffix: String)?
    private var manualShift = false
    private var currentAdaptiveProbs: [Float] = []
    private var currentAdaptiveConfidence: Float = 0
    private var isClipboardPanelOpen = false
    private var clipboardStatusHint = ""
    private var clipboardTask: Task<Void, Never>?

    private var privateField: Bool { field.isPrivate }

    private func checkFirstKey() {
        guard needsFirstKeyCheck else { return }
        needsFirstKeyCheck = false
        refreshField()
    }

    @discardableResult
    private func refreshField() -> Bool {
        let proxy = textDocumentProxy
        let trait = proxy.textContentType
        let protected = proxy.isSecureTextEntry == true || trait == .password
            || trait == .newPassword || trait == .creditCardNumber
        let otp = trait == .oneTimeCode
        let textKeyboard = otp && [.default, .webSearch, .twitter].contains(proxy.keyboardType ?? .default)
        let kind = KeyboardFieldPolicy.Kind(protected: protected, oneTimeCode: otp, textKeyboard: textKeyboard)
        updateReturnKeyMetadata()
        let wasPrivate = privateField
        guard field.update(document: proxy.documentIdentifier, kind: kind) else { return false }

        // Never commit pending text into the new field, even if both are public.
        autoSpace = nil
        englishWordBuffer = ""
        englishDocument = nil
        manualShift = false
        if !isCapsLocked { isShifted = false }
        confirmedLetters = nil
        inlineDocumentID = nil
        lastDirectInsertedChar = nil
        cachedPrevCJKContext = ""
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        rootView.dismissCandidateControlBar()
        if privateField { startupTask?.cancel() }
        activeAIResult = nil
        originalText = ""
        currentInsertedLength = 0
        predictionGeneration &+= 1
        nextWordPredictions = []
        cancelActiveAI(renderAfter: false)
        stopPreview(renderAfter: false)
        if hasAppeared && storesReady && !privateField {
            if wasPrivate {
                startSessionServices(renderAfter: false)
            } else {
                enableConfiguredPreview()
            }
        }
        clearComposing()
        return true
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        [.left, .right, .bottom]
    }

    override func loadView() {
        let audible = AudibleInputView(frame: .zero, inputViewStyle: .keyboard)
        audible.allowsSelfSizing = true
        audible.isMultipleTouchEnabled = true
        audible.backgroundColor = .clear
        self.inputView = audible
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        rootView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootView)
        NSLayoutConstraint.activate([
            rootView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rootView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootView.topAnchor.constraint(equalTo: view.topAnchor),
            rootView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        let hc = view.heightAnchor.constraint(equalToConstant: 260)
        hc.priority = UILayoutPriority(999)
        hc.isActive = true
        self.heightConstraint = hc

        wireRootViewCallbacks()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncConfigFromStore(resetCandidates: true)
        needsFirstKeyCheck = true
        if !refreshField() { render() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        needsFirstKeyCheck = true
        if !refreshField() { render() }
        hasAppeared = true
        disableWindowSystemGestureTouchDelay()
        syncInlineDocumentCandidatesIfNeeded()
        if composingRaw.isEmpty && inlineDocumentPinyin.isEmpty {
            scheduleNextWordPredictions()
        }
        if storesReady { startSessionServices() }
    }

    private func enableConfiguredPreview() {
        if ConfigStore.shared.config.enablePausePreview && hasFullAccess && !privateField && !previewEnabled {
            previewDocument = textDocumentProxy.documentIdentifier
            previewEnabled = true
        }
    }

    private func startSessionServices(renderAfter: Bool = true) {
        let cfg = ConfigStore.shared.config
        let hasHost = !cfg.hostURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if cfg.enableHaptics {
            lightFeedback.prepare()
            mediumFeedback.prepare()
        }
        updateReturnKeyMetadata()
        enableConfiguredPreview()
        if renderAfter && previewEnabled { render() }
        guard !privateField, hasFullAccess, hasHost else { return }
        startupTask?.cancel()
        startupTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.hasAppeared == true, cfg == ConfigStore.shared.config else { return }
            if cfg.enableAutoLexiconSync || !ConfigStore.shared.isUsingAppGroup {
                await LearningSyncManager.shared.syncNow(config: cfg, silent: true)
            }
            guard !Task.isCancelled, self?.hasAppeared == true, cfg == ConfigStore.shared.config,
                  cfg.enableClipboardSync else { return }
            await ClipboardSyncManager.shared.syncNow(config: cfg, silent: true, client: "ios-keyboard")
            if !Task.isCancelled, let self, self.isClipboardPanelOpen { self.render() }
        }
    }

    private func disableWindowSystemGestureTouchDelay() {
        guard let recognizers = view.window?.gestureRecognizers else { return }
        for recognizer in recognizers {
            recognizer.delaysTouchesBegan = false
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        hasAppeared = false
        if !composingRaw.isEmpty && !privateField { refreshField() }
        sessionGeneration &+= 1
        predictionGeneration &+= 1
        queryGeneration &+= 1
        startupTask?.cancel()
        startupTask = nil
        autoSpace = nil
        finalizeActiveAIFeedbackIfNeeded()
        stopPreview(renderAfter: false)
        autoPauseTask?.cancel()
        autoPauseTask = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        isClipboardPanelOpen = false
        rootView.dismissCandidateControlBar()
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        cancelActiveAI(renderAfter: false)
        if !privateField && !composingRaw.isEmpty {
            commitRawComposing()
        } else {
            clearComposing()
        }
        field.endSession()
        englishWordBuffer = ""
        manualShift = false
        englishDocument = nil
        pinyinQueue.async { AdaptiveHitTargetEngine.shared.endSession() }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        guard hasAppeared else { return }
        if refreshField() { needsFirstKeyCheck = true }
        // UIKit also sends changes within one field. Keep its local buffer intact.
        guard !privateField else { return }
        if ProcessInfo.processInfo.systemUptime > suppressNextTextDidChangeResetUntil {
            misselectionTracker.reset()
            if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        }
        // Only inspect document text when not actively composing on the soft keyboard
        if composingRaw.isEmpty {
            syncInlineDocumentCandidatesIfNeeded()
            if inlineDocumentPinyin.isEmpty {
                scheduleNextWordPredictions()
            }
        }
    }

    // MARK: - Wiring

    private func wireRootViewCallbacks() {
        rootView.onKeyTouch = { [weak self] in self?.checkFirstKey() }
        rootView.onLetterDownFeedback = { [weak self] in
            self?.playKeySound(.letter)
            self?.hapticLight()
        }
        rootView.onCommitLetter = { [weak self] key in
            self?.handleLetterInput(key)
        }
        rootView.onCommitSymbol = { [weak self] sym, needsFeedback in
            self?.checkFirstKey()
            if needsFeedback {
                self?.playKeySound(.letter)
                self?.hapticLight()
            }
            self?.insertDirectText(sym)
        }
        rootView.onT9Digit = { [weak self] digit in
            self?.checkFirstKey()
            self?.playKeySound(.letter)
            self?.hapticLight()
            self?.handleT9DigitInput(digit)
        }
        rootView.onSelectT9Syllable = { [weak self] syl in
            self?.playKeySound(.letter)
            self?.hapticLight()
            self?.selectT9Syllable(syl)
        }
        rootView.onShiftOrPunctToggle = { [weak self] in
            guard let self else { return }
            switch self.keyboardPage {
            case .letters:
                self.tapShift()
            case .numbers:
                self.playKeySound(.modifier)
                self.hapticLight()
                self.keyboardPage = .symbols
                self.render()
            case .symbols:
                self.playKeySound(.modifier)
                self.hapticLight()
                self.keyboardPage = .numbers
                self.render()
            }
        }
        rootView.onDeleteOne = { [weak self] in
            self?.checkFirstKey()
            self?.playKeySound(.delete)
            self?.hapticLight()
            self?.handleDeleteBackward()
        }
        rootView.onDeleteWordSwipe = { [weak self] in
            self?.playKeySound(.delete)
            self?.hapticMedium()
            self?.handleDeleteWordSwipe()
        }
        rootView.onClearOrPeriod = { [weak self] in
            self?.checkFirstKey()
            guard let self else { return }
            if !self.composingRaw.isEmpty {
                self.playKeySound(.delete)
                self.hapticLight()
                self.clearComposing()
            } else {
                self.playKeySound(.letter)
                self.hapticLight()
                self.insertDirectText(self.useChinesePunctuation ? "。" : ".")
            }
        }
        rootView.onToggleSymbols = { [weak self] in
            guard let self else { return }
            self.playKeySound(.modifier)
            self.hapticLight()
            self.keyboardPage = (self.keyboardPage == .letters) ? .numbers : .letters
            self.render()
        }
        rootView.onToggleChineseEnglish = { [weak self] in
            self?.toggleChineseEnglish()
        }
        rootView.onNextKeyboard = { [weak self] in
            self?.playKeySound(.modifier)
            self?.advanceToNextInputMode()
        }
        rootView.onSpaceTap = { [weak self] in
            self?.playKeySound(.modifier)
            self?.hapticLight()
            self?.handleSpaceKey()
        }
        rootView.onSpaceMoveCursor = { [weak self] delta in
            self?.moveCursor(by: delta)
        }
        rootView.onSpaceStartTrackpad = { [weak self] in
            self?.hapticMedium()
        }
        rootView.onReturnTap = { [weak self] in
            self?.playKeySound(.modifier)
            self?.hapticLight()
            self?.handleReturnKey()
        }
        rootView.onTriggerAction = { [weak self] action in
            self?.checkFirstKey()
            self?.playKeySound(.modifier)
            self?.hapticMedium()
            self?.triggerTransform(action: action)
        }
        rootView.onToggleClipboard = { [weak self] in
            self?.toggleClipboardPanel()
        }
        rootView.onSelectClipboardItem = { [weak self] item in
            self?.insertClipboardItem(item)
        }
        rootView.onPushLocalClipboard = { [weak self] in
            self?.pushLocalClipboard()
        }
        rootView.onRefreshClipboard = { [weak self] in
            self?.refreshClipboard(force: true, silent: false)
        }
        rootView.onCloseClipboard = { [weak self] in
            self?.closeClipboardPanel()
        }
        rootView.onTogglePreview = { [weak self] in
            self?.checkFirstKey()
            self?.playKeySound(.modifier)
            self?.togglePreview()
        }
        rootView.onToggleLayout = { [weak self] in
            self?.toggleLayoutMode()
        }
        rootView.onCycleScheme = { [weak self] in
            self?.cyclePinyinScheme()
        }
        rootView.onCycleModel = { [weak self] in
            self?.cycleModel()
        }
        rootView.onImportConfig = { [weak self] in
            self?.importConfigFromPasteboard()
        }
        rootView.onSelectPrediction = { [weak self] word in
            self?.checkFirstKey()
            self?.commitNextWordPrediction(word)
        }
        rootView.onSelectLocalCandidate = { [weak self] idx in
            self?.checkFirstKey()
            self?.playKeySound(.letter)
            self?.hapticLight()
            self?.commitLocalCandidate(at: idx)
        }
        rootView.onSelectAICandidate = { [weak self] idx in
            self?.playKeySound(.letter)
            self?.hapticLight()
            self?.switchCandidate(to: idx)
        }
        rootView.onClearComposing = { [weak self] in
            self?.playKeySound(.delete)
            self?.clearComposing()
        }
        rootView.onRevertAI = { [weak self] in
            self?.playKeySound(.modifier)
            self?.hapticLight()
            self?.revertActiveReplacement()
        }
        rootView.onCancelAI = { [weak self] in
            self?.cancelActiveAI()
        }
        rootView.onDismissError = { [weak self] in
            self?.barState = .idle
            self?.render()
        }
        rootView.isCandidatePinned = { [weak self] idx in
            self?.isLocalCandidatePinned(at: idx) ?? false
        }
        rootView.onControlCandidate = { [weak self] idx, action in
            self?.handleCandidateControl(at: idx, action: action)
        }
        rootView.onAdaptiveLetterCommitted = { [weak self] resolution, probs, ctxSig, canvasWidth in
            guard let self, self.isAdaptiveHitTargetActive else { return nil }
            AdaptiveHitTargetEngine.shared.recordPendingKeystroke(
                resolution,
                nextLetterProbs: probs,
                contextSignature: ctxSig,
                canvasWidth: canvasWidth
            )
            return self.computeAdaptivePrediction()
        }
    }

    // MARK: - Adaptive Hit Target Helpers

    private var isAdaptiveHitTargetActive: Bool {
        let cfg = ConfigStore.shared.config
        return storesReady && cfg.enableAdaptiveHitTarget
            && layoutMode == .qwerty26
            && keyboardPage == .letters
            && !privateField
            && !isShifted
            && !isCapsLocked
    }

    private var currentAdaptiveContextSignature: String {
        if isChineseMode {
            return "zh:\(composingRaw)"
        } else {
            return "en:\(englishWordBuffer.lowercased())"
        }
    }

    private func computeAdaptivePrediction() -> (probs: [Float], confidence: Float, contextSignature: String) {
        guard isAdaptiveHitTargetActive else {
            currentAdaptiveProbs = []
            currentAdaptiveConfidence = 0
            return ([], 0, "")
        }
        let cfg = ConfigStore.shared.config
        let activeComposing = isChineseMode ? composingRaw : englishWordBuffer.lowercased()
        let pred = LocalPinyinEngine.shared.predictNextLetterWeights(
            composing: activeComposing,
            isChineseMode: isChineseMode,
            scheme: cfg.pinyinScheme,
            fuzzyOptions: cfg.fuzzyPinyinOptions
        )
        currentAdaptiveProbs = pred.probs
        currentAdaptiveConfidence = pred.confidence
        return (pred.probs, pred.confidence, currentAdaptiveContextSignature)
    }

    private func syncAdaptivePredictionToCanvas() {
        let cfg = ConfigStore.shared.config
        let active = isAdaptiveHitTargetActive
        let pred = computeAdaptivePrediction()
        rootView.updateAdaptivePrediction(
            enabled: active,
            debugOverlay: cfg.enableAdaptiveHitTargetDebugOverlay,
            probs: pred.probs,
            confidence: pred.confidence,
            contextSignature: pred.contextSignature
        )
    }

    // MARK: - Audio, Haptics & Config

    private var useChinesePunctuation: Bool {
        isChineseMode && !ConfigStore.shared.config.enableProgrammerPunctuation
    }

    func playKeySound(_ kind: KeySoundKind) {
        guard ConfigStore.shared.config.enableKeyClicks else { return }
        let soundID: SystemSoundID
        switch kind {
        case .letter: soundID = 1123
        case .delete: soundID = 1155
        case .modifier: soundID = 1156
        }
        audioQueue.async {
            AudioServicesPlaySystemSound(soundID)
        }
    }

    private func hapticLight() {
        guard ConfigStore.shared.config.enableHaptics else { return }
        lightFeedback.impactOccurred()
        lightFeedback.prepare()
    }

    private func hapticMedium() {
        guard ConfigStore.shared.config.enableHaptics else { return }
        mediumFeedback.impactOccurred()
        mediumFeedback.prepare()
    }

    private func syncConfigFromStore(resetCandidates: Bool = false) {
        let old = ConfigStore.shared.config
        ConfigStore.shared.reload()
        let cfg = ConfigStore.shared.config
        if resetCandidates || old.learningScope != cfg.learningScope || !old.sameLearningSettings(as: cfg) {
            startupTask?.cancel()
            englishDocument = nil
            storesReady = false
            sessionGeneration &+= 1
            let generation = sessionGeneration
            pinyinQueue.async { [weak self] in
                LocalLearningStore.shared.configureLearning(cfg)
                LocalLearningStore.shared.selectScope(cfg.learningScope)
                TypingMetricsStore.shared.selectScope(cfg.learningScope)
                ConsecutivePhraseTracker.shared.selectScope(cfg.learningScope)
                AdaptiveHitTargetEngine.shared.flushPersistence()
                LocalPinyinEngine.shared.ensureLoaded()
                DispatchQueue.main.async {
                    guard let self, self.sessionGeneration == generation else { return }
                    self.storesReady = true
                    self.syncAdaptivePredictionToCanvas()
                    if self.hasAppeared { self.startSessionServices() }
                }
            }
            predictionGeneration &+= 1
            queryGeneration &+= 1
            nextWordPredictions = []
            cachedPrevCJKContext = ""
            inlineDocumentPinyin = ""
            lastResolvedComposingRaw = ""
            if case .localComposing = barState { barState = .idle }
        }
        layoutMode = cfg.keyboardLayout
        if !cfg.enableLocalPinyin {
            field.disableChinese()
        }
    }

    private func updateReturnKeyMetadata() {
        switch textDocumentProxy.returnKeyType ?? .default {
        case .search: returnKeyTitle = "搜索"; returnKeyProminent = true
        case .send: returnKeyTitle = "发送"; returnKeyProminent = true
        case .go: returnKeyTitle = "前往"; returnKeyProminent = true
        case .done: returnKeyTitle = "完成"; returnKeyProminent = true
        case .join: returnKeyTitle = "加入"; returnKeyProminent = true
        case .next: returnKeyTitle = "下一项"; returnKeyProminent = true
        case .route: returnKeyTitle = "路线"; returnKeyProminent = true
        case .continue: returnKeyTitle = "继续"; returnKeyProminent = true
        default: returnKeyTitle = "换行"; returnKeyProminent = false
        }
    }

    private func render() {
        let cfg = ConfigStore.shared.config
        rootView.privateSpaceTitle = field.spaceTitle
        rootView.hasContextForControl = !cachedPrevCJKContext.isEmpty || (hasAppeared && !nextWordPredictions.isEmpty && isChineseMode)
        let adaptiveActive = isAdaptiveHitTargetActive
        let pred = computeAdaptivePrediction()
        rootView.applyState(
            barState: barState,
            keyboardPage: keyboardPage,
            isShifted: isShifted,
            isCapsLocked: isCapsLocked,
            isChineseMode: isChineseMode,
            useChinesePunct: useChinesePunctuation,
            layoutMode: layoutMode,
            pinyinScheme: cfg.pinyinScheme,
            previewEnabled: previewEnabled,
            activeModelName: cfg.activeProfileDisplayName,
            isUsingAppGroup: ConfigStore.shared.isUsingAppGroup,
            hasActiveComposing: !composingRaw.isEmpty || !inlineDocumentPinyin.isEmpty,
            needsGlobeKey: needsInputModeSwitchKey,
            returnKeyTitle: returnKeyTitle,
            returnKeyProminent: returnKeyProminent,
            t9Syllables: t9Syllables,
            selectedT9Syllable: selectedT9Syllable,
            nextWordPredictions: nextWordPredictions,
            clipboardPanelVisible: isClipboardPanelOpen,
            clipboardItems: isClipboardPanelOpen ? ClipboardSyncManager.shared.items : [],
            clipboardStatus: clipboardStatusHint,
            adaptiveEnabled: adaptiveActive,
            adaptiveDebugOverlay: cfg.enableAdaptiveHitTargetDebugOverlay,
            adaptiveProbs: pred.probs,
            adaptiveConfidence: pred.confidence,
            adaptiveContextSignature: pred.contextSignature
        )
    }

    private func tapShift() {
        playKeySound(.modifier)
        hapticLight()
        let now = ProcessInfo.processInfo.systemUptime
        if isCapsLocked {
            isCapsLocked = false
            isShifted = false
        } else if isShifted && (now - lastShiftTapTime) < 0.35 {
            isCapsLocked = true
            isShifted = true
        } else {
            isShifted.toggle()
        }
        manualShift = true
        lastShiftTapTime = now
        render()
    }

    private func toggleChineseEnglish() {
        guard !privateField || ConfigStore.shared.config.enableLocalPinyin else { return }
        playKeySound(.modifier)
        hapticLight()
        if !composingRaw.isEmpty { commitRawComposing() }
        englishWordBuffer = ""
        englishDocument = nil
        if storesReady { AdaptiveHitTargetEngine.shared.discardPendingBuffer() }
        clearInlineDocumentCandidates()
        field.toggleLanguage()
        isShifted = false
        isCapsLocked = false
        autoSpace = nil
        manualShift = false
        predictionGeneration &+= 1
        nextWordPredictions = []
        render()
        scheduleNextWordPredictions()
    }

    private func toggleLayoutMode() {
        playKeySound(.modifier)
        hapticLight()
        if !composingRaw.isEmpty { clearComposing() }
        englishWordBuffer = ""
        englishDocument = nil
        if storesReady { AdaptiveHitTargetEngine.shared.discardPendingBuffer() }
        clearInlineDocumentCandidates()
        layoutMode = layoutMode == .qwerty26 ? .t9 : .qwerty26
        ConfigStore.shared.config.keyboardLayout = layoutMode
        keyboardPage = .letters
        render()
    }

    private func cyclePinyinScheme() {
        playKeySound(.modifier)
        hapticLight()
        if !composingRaw.isEmpty { clearComposing() }
        englishWordBuffer = ""
        englishDocument = nil
        if storesReady { AdaptiveHitTargetEngine.shared.discardPendingBuffer() }
        let all = PinyinScheme.allCases
        let current = ConfigStore.shared.config.pinyinScheme
        let nextIndex = ((all.firstIndex(of: current) ?? -1) + 1) % all.count
        let nextScheme = all[nextIndex]
        ConfigStore.shared.config.pinyinScheme = nextScheme
        if nextScheme != .quanpin && layoutMode == .t9 {
            layoutMode = .qwerty26
            ConfigStore.shared.config.keyboardLayout = .qwerty26
            keyboardPage = .letters
        }
        render()
    }

    private func cycleModel() {
        playKeySound(.modifier)
        hapticLight()
        let profiles = ConfigStore.shared.config.cachedProfiles
        guard !profiles.isEmpty else {
            barState = .error(message: "请先在 TypeFlow 主 App 拉取主机模型")
            render()
            return
        }
        let currentID = ConfigStore.shared.config.selectedProfileID
        let nextID: String
        if currentID.isEmpty {
            nextID = profiles[0].id
        } else if let idx = profiles.firstIndex(where: { $0.id == currentID }) {
            nextID = idx + 1 < profiles.count ? profiles[idx + 1].id : ""
        } else {
            nextID = ""
        }
        ConfigStore.shared.config.selectedProfileID = nextID
        render()
    }

    private func importConfigFromPasteboard() {
        playKeySound(.modifier)
        guard let str = UIPasteboard.general.string, !str.isEmpty else {
            barState = .error(message: "剪贴板为空，请先在主 App 复制配置 JSON")
            render()
            return
        }
        if ConfigStore.shared.importJSON(str) {
            syncConfigFromStore(resetCandidates: true)
            barState = .error(message: "已导入主机配置（\(ConfigStore.shared.config.activeProfileDisplayName)）")
            render()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                if case .error(let msg) = self.barState, msg.hasPrefix("已导入") {
                    self.barState = .idle
                    self.render()
                }
            }
        } else {
            barState = .error(message: "剪贴板不是有效的 TypeFlow 配置 JSON")
            render()
        }
    }

    // MARK: - Cross-Device Clipboard Panel

    private func toggleClipboardPanel() {
        playKeySound(.modifier)
        hapticLight()
        if isClipboardPanelOpen {
            isClipboardPanelOpen = false
            clipboardStatusHint = ""
            render()
            return
        }
        let cfg = ConfigStore.shared.config
        ClipboardSyncManager.shared.refreshScopeIfNeeded(config: cfg)
        isClipboardPanelOpen = true
        if !hasFullAccess {
            clipboardStatusHint = "需要完全访问"
            render()
            return
        }
        let hasHost = !cfg.hostURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasHost {
            clipboardStatusHint = "请先配置主机地址"
            render()
            return
        }
        if !cfg.enableClipboardSync {
            clipboardStatusHint = "跨端剪贴板同步已关闭"
            render()
            return
        }
        clipboardStatusHint = ClipboardSyncManager.shared.items.isEmpty ? "正在同步…" : ""
        render()
        refreshClipboard(force: false, silent: true)
    }

    private func closeClipboardPanel() {
        guard isClipboardPanelOpen else { return }
        playKeySound(.modifier)
        isClipboardPanelOpen = false
        clipboardStatusHint = ""
        render()
    }

    private func insertClipboardItem(_ item: SyncedClipboardItem) {
        playKeySound(.letter)
        hapticLight()
        finalizeActiveAIFeedbackIfNeeded()
        if !composingRaw.isEmpty { commitBestOrRawBeforePunctuation() }
        clearInlineDocumentCandidates()
        isClipboardPanelOpen = false
        clipboardStatusHint = ""
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        textDocumentProxy.insertText(item.text)
        render()
        didEditText()
    }

    private func pushLocalClipboard() {
        playKeySound(.modifier)
        hapticLight()
        guard hasFullAccess else {
            clipboardStatusHint = "需要完全访问"
            render()
            return
        }
        guard let raw = UIPasteboard.general.string,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clipboardStatusHint = "本机剪贴板为空"
            render()
            return
        }
        let cfg = ConfigStore.shared.config
        clipboardStatusHint = "正在推送…"
        render()
        clipboardTask?.cancel()
        clipboardTask = Task { @MainActor [weak self] in
            let res = await ClipboardSyncManager.shared.pushText(raw, config: cfg, client: "ios-keyboard")
            guard !Task.isCancelled, let self else { return }
            self.clipboardStatusHint = res.message
            self.render()
        }
    }

    private func refreshClipboard(force: Bool, silent: Bool) {
        if !silent {
            playKeySound(.modifier)
            hapticLight()
        }
        guard hasFullAccess else {
            clipboardStatusHint = "需要完全访问"
            render()
            return
        }
        let cfg = ConfigStore.shared.config
        if !silent {
            clipboardStatusHint = "正在刷新…"
            render()
        }
        clipboardTask?.cancel()
        clipboardTask = Task { @MainActor [weak self] in
            await ClipboardSyncManager.shared.syncNow(config: cfg, force: force, silent: silent, client: "ios-keyboard")
            guard !Task.isCancelled, let self else { return }
            if ClipboardSyncManager.shared.items.isEmpty {
                self.clipboardStatusHint = ClipboardSyncManager.shared.lastStatus
            } else {
                self.clipboardStatusHint = silent ? "" : ClipboardSyncManager.shared.lastStatus
            }
            self.render()
        }
    }

    // MARK: - High-Speed Asynchronous Local Composing

    private func handleLetterInput(_ ch: String) {
        finalizeActiveAIFeedbackIfNeeded()
        inlineDocumentPinyin = ""
        if case .ready = barState { barState = .idle }

        let config = ConfigStore.shared.config
        let shouldCompose = isChineseMode && config.enableLocalPinyin && !isCapsLocked
            && (!isShifted || layoutMode == .qwerty26)
        if shouldCompose, ch.count == 1, let scalar = ch.lowercased().unicodeScalars.first, (97...122).contains(scalar.value) {
            // Only perform ONE XPC context read when starting a new composing word!
            if composingRaw.isEmpty {
                cachedPrevCJKContext = privateField ? "" : currentPrevCJKContext(maxChars: 12)
            }
            composingRaw.append(isShifted ? ch.uppercased() : ch)
            isShifted = false
            selectedT9Syllable = nil
            // Immediate 0.01ms zero-flicker incremental display preserving existing syllable spaces
            let optimistic = !storesReady ? composingRaw : LocalPinyinEngine.shared.quickIncrementalDisplay(
                previousDisplay: lastSegmentedDisplay,
                previousRaw: lastSegmentedRaw,
                newRaw: composingRaw,
                scheme: config.pinyinScheme
            )
            lastSegmentedDisplay = optimistic
            lastSegmentedRaw = composingRaw
            rootView.updateComposingDisplayImmediately(optimistic)
            scheduleAsyncLocalQuery()
            scheduleBackgroundAIHelpers()
        } else {
            if !composingRaw.isEmpty {
                commitBestOrRawBeforePunctuation()
            }
            if isChineseMode || privateField {
                if storesReady { AdaptiveHitTargetEngine.shared.discardPendingBuffer() }
            }
            autoSpace = nil
            textDocumentProxy.insertText(ch)
            if isShifted && !isCapsLocked && keyboardPage == .letters {
                isShifted = false
                render()
            }
            didEditText()
        }
    }

    private func handleT9DigitInput(_ digit: String) {
        finalizeActiveAIFeedbackIfNeeded()
        inlineDocumentPinyin = ""
        if case .ready = barState { barState = .idle }
        let config = ConfigStore.shared.config
        if isChineseMode && config.enableLocalPinyin {
            if composingRaw.isEmpty {
                cachedPrevCJKContext = privateField ? "" : currentPrevCJKContext(maxChars: 12)
            }
            composingRaw.append(digit)
            selectedT9Syllable = nil
            lastSegmentedDisplay = composingRaw
            lastSegmentedRaw = composingRaw
            rootView.updateComposingDisplayImmediately(composingRaw)
            scheduleAsyncLocalQuery()
            scheduleBackgroundAIHelpers()
        } else {
            textDocumentProxy.insertText(digit)
            didEditText()
        }
    }

    private func selectT9Syllable(_ syllable: String) {
        selectedT9Syllable = (selectedT9Syllable == syllable) ? nil : syllable
        scheduleAsyncLocalQuery()
    }

    private func scheduleAsyncLocalQuery() {
        let raw = composingRaw
        guard !raw.isEmpty else {
            queryGeneration &+= 1
            t9Syllables = []
            selectedT9Syllable = nil
            if case .localComposing = barState { barState = .idle }
            render()
            return
        }

        queryGeneration &+= 1
        if let literal = PinyinQueryResult.literalIfShifted(raw) {
            applyComposingResult(literal, raw: raw)
            render()
            return
        }
        let gen = queryGeneration
        let isT9 = layoutMode == .t9 && raw.allSatisfy { $0 >= "2" && $0 <= "9" }
        let pinnedSyl = selectedT9Syllable
        let prev = cachedPrevCJKContext
        let cfg = ConfigStore.shared.config
        let scheme = cfg.pinyinScheme
        let fuzzyOptions = cfg.fuzzyPinyinOptions
        let isPrivate = privateField

        pinyinQueue.async { [weak self] in
            let startTime = CFAbsoluteTimeGetCurrent()
            let result: PinyinQueryResult
            if isT9 {
                result = LocalPinyinEngine.shared.queryT9(digits: raw, selectedSyllable: pinnedSyl, prevText: prev, dictionaryOnly: isPrivate)
            } else {
                result = LocalPinyinEngine.shared.query(rawInput: raw, prevText: prev, scheme: scheme, fuzzyOptions: fuzzyOptions, dictionaryOnly: isPrivate)
            }
            let latencyMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            if !isPrivate && cfg.permitsLearning([raw], context: prev) {
                let top1 = result.candidates.first?.text ?? ""
                let hadInitialsRecall = result.candidates.prefix(5).contains { $0.isPersonal }
                TypingMetricsStore.shared.recordCandidateGeneration(
                    code: raw,
                    prevText: prev,
                    top1: top1,
                    latencyMs: latencyMs,
                    hadInitialsRecall: hadInitialsRecall
                )
            }
            DispatchQueue.main.async {
                guard let self, self.queryGeneration == gen, self.composingRaw == raw else { return }
                self.applyComposingResult(result, raw: raw)
                self.render()
            }
        }
    }

    private func commitLocalCandidate(at index: Int) {
        // Candidate taps can arrive before the async lookup for the last key.
        ensureComposingCandidatesUpToDate()
        guard case .localComposing(_, let candidates) = barState,
              candidates.indices.contains(index) else { return }

        let chosen = candidates[index]
        let top1 = candidates.first?.text ?? ""

        // Case A: Hardware keyboard inline pinyin
        if composingRaw.isEmpty && !inlineDocumentPinyin.isEmpty {
            let inline = inlineDocumentPinyin
            guard !privateField, inlineDocumentID == textDocumentProxy.documentIdentifier,
                  trailingLowercasePinyinInDocument() == inline else {
                clearInlineDocumentCandidates()
                return
            }
            queryGeneration &+= 1
            let consume = min(inline.count, max(1, chosen.consumedCount))
            let consumedCode = String(inline.prefix(consume))
            let remaining = String(inline.dropFirst(consume))
            let prevContext = trailingCJKBefore(asciiTailLength: inline.count, maxChars: 12)
            let cfg = ConfigStore.shared.config
            let committedText = chosen.text
            suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
            let before = String((textDocumentProxy.documentContextBeforeInput ?? inline).dropLast(inline.count))
            confirmedLetters = ConfirmedLetterBoundary(document: textDocumentProxy.documentIdentifier,
                before: before, inserted: committedText)
            if committedText != consumedCode {
                replaceInDocument(deleteCount: inline.count, newText: committedText + remaining)
            }
            recordAdaptiveCommit(code: consumedCode, chosen: chosen, rank: index + 1, top1: top1, prevContext: prevContext, config: cfg)
            if remaining.isEmpty {
                inlineDocumentPinyin = ""
                cachedPrevCJKContext = String((prevContext + chosen.text).suffix(12))
                barState = .idle
                render()
                scheduleNextWordPredictions(context: cachedPrevCJKContext)
            } else {
                inlineDocumentPinyin = remaining
                barState = .localComposing(display: remaining, candidates: [])
                render()
                cachedPrevCJKContext = String((prevContext + chosen.text).suffix(12))
                queryGeneration &+= 1
                let gen = queryGeneration
                let prev = cachedPrevCJKContext
                let cfg = ConfigStore.shared.config
                let scheme = cfg.pinyinScheme
                let fuzzyOptions = cfg.fuzzyPinyinOptions
                let isPrivate = privateField
                pinyinQueue.async { [weak self] in
                    let startTime = CFAbsoluteTimeGetCurrent()
                    let nextRes = LocalPinyinEngine.shared.query(rawInput: remaining, prevText: prev, scheme: scheme, fuzzyOptions: fuzzyOptions, dictionaryOnly: isPrivate)
                    let latencyMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                    if !isPrivate && cfg.permitsLearning([remaining], context: prev) {
                        let nextTop1 = nextRes.candidates.first?.text ?? ""
                        let hadInitialsRecall = nextRes.candidates.prefix(5).contains { $0.isPersonal }
                        TypingMetricsStore.shared.recordCandidateGeneration(
                            code: remaining,
                            prevText: prev,
                            top1: nextTop1,
                            latencyMs: latencyMs,
                            hadInitialsRecall: hadInitialsRecall
                        )
                    }
                    DispatchQueue.main.async {
                        guard let self, self.queryGeneration == gen else { return }
                        self.barState = nextRes.candidates.isEmpty ? .idle : .localComposing(display: nextRes.segmentedDisplay, candidates: nextRes.candidates)
                        self.render()
                    }
                }
            }
            return
        }

        // Case B: Soft keyboard composing buffer
        guard !composingRaw.isEmpty else { return }
        let prevContext = cachedPrevCJKContext
        let raw = composingRaw
        let consume = min(raw.count, max(1, chosen.consumedCount))
        let consumedCode = String(raw.prefix(consume))
        let remaining = String(raw.dropFirst(consume))
        let cfg = ConfigStore.shared.config

        if storesReady && !privateField && layoutMode == .qwerty26 {
            AdaptiveHitTargetEngine.shared.recordConfirmedCommit(
                consumedLetterCount: consume,
                canvasWidth: rootView.canvasWidth
            )
        }

        let committedText = chosen.text
        suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
        insertComposedText(committedText)
        if !privateField { cachedPrevCJKContext = String((prevContext + chosen.text).suffix(12)) }

        let learningCode: String? = {
            if consumedCode.allSatisfy({ $0 >= "a" && $0 <= "z" }) { return consumedCode }
            if let syl = selectedT9Syllable, syl.count == consume { return syl }
            return nil
        }()
        if let code = learningCode {
            recordAdaptiveCommit(code: code, chosen: chosen, rank: index + 1, top1: top1, prevContext: prevContext, config: cfg)
        }

        composingRaw = remaining
        lastResolvedComposingRaw = ""
        lastResolvedT9Syllable = nil
        selectedT9Syllable = nil
        if remaining.isEmpty {
            queryGeneration &+= 1
            lastSegmentedDisplay = ""
            lastSegmentedRaw = ""
            t9Syllables = []
            barState = .idle
            autoPauseTask?.cancel()
            preview?.task.cancel()
            preview = nil
            render()
            scheduleNextWordPredictions(context: cachedPrevCJKContext)
        } else {
            let optimistic = !storesReady ? composingRaw : LocalPinyinEngine.shared.quickIncrementalDisplay(
                previousDisplay: lastSegmentedDisplay,
                previousRaw: raw,
                newRaw: remaining,
                scheme: ConfigStore.shared.config.pinyinScheme
            )
            lastSegmentedDisplay = optimistic
            lastSegmentedRaw = remaining
            rootView.updateComposingDisplayImmediately(optimistic)
            syncAdaptivePredictionToCanvas()
            scheduleAsyncLocalQuery()
            scheduleBackgroundAIHelpers()
        }
    }

    private func insertComposedText(_ text: String) {
        if !privateField, let last = text.last, last >= "a", last <= "z" {
            confirmedLetters = ConfirmedLetterBoundary(document: textDocumentProxy.documentIdentifier,
                before: textDocumentProxy.documentContextBeforeInput ?? "", inserted: text)
        } else {
            confirmedLetters = nil
        }
        textDocumentProxy.insertText(text)
    }

    private func commitRawComposing() {
        let raw = composingRaw
        guard !raw.isEmpty else { return }
        if storesReady && !privateField && layoutMode == .qwerty26 {
            AdaptiveHitTargetEngine.shared.recordConfirmedCommit(
                consumedLetterCount: nil,
                canvasWidth: rootView.canvasWidth
            )
        }
        let textToInsert = (layoutMode == .t9 && raw.allSatisfy { $0 >= "2" && $0 <= "9" })
            ? (selectedT9Syllable ?? raw)
            : raw
        clearComposing()
        insertComposedText(textToInsert)
        didEditText()
    }

    private func ensureComposingCandidatesUpToDate() {
        guard !composingRaw.isEmpty else { return }
        if lastResolvedComposingRaw == composingRaw && lastResolvedT9Syllable == selectedT9Syllable,
           case .localComposing = barState {
            return
        }
        // A fast space during cold start must never run a second dictionary load on the UI thread.
        guard storesReady else {
            barState = .idle
            return
        }
        let raw = composingRaw
        let isT9 = layoutMode == .t9 && raw.allSatisfy { $0 >= "2" && $0 <= "9" }
        let cfg = ConfigStore.shared.config
        let startTime = CFAbsoluteTimeGetCurrent()
        let result: PinyinQueryResult
        if isT9 {
            result = LocalPinyinEngine.shared.queryT9(digits: raw, selectedSyllable: selectedT9Syllable, prevText: cachedPrevCJKContext, dictionaryOnly: privateField)
        } else {
            result = LocalPinyinEngine.shared.query(rawInput: raw, prevText: cachedPrevCJKContext, scheme: cfg.pinyinScheme, fuzzyOptions: cfg.fuzzyPinyinOptions, dictionaryOnly: privateField)
        }
        let latencyMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        if !privateField && cfg.permitsLearning([raw], context: cachedPrevCJKContext) {
            let top1 = result.candidates.first?.text ?? ""
            let hadInitialsRecall = result.candidates.prefix(5).contains { $0.isPersonal }
            TypingMetricsStore.shared.recordCandidateGeneration(
                code: raw,
                prevText: cachedPrevCJKContext,
                top1: top1,
                latencyMs: latencyMs,
                hadInitialsRecall: hadInitialsRecall
            )
        }
        queryGeneration &+= 1
        applyComposingResult(result, raw: raw)
    }

    private func applyComposingResult(_ result: PinyinQueryResult, raw: String) {
        t9Syllables = result.t9Syllables
        lastSegmentedDisplay = result.segmentedDisplay
        lastSegmentedRaw = raw
        lastResolvedComposingRaw = raw
        lastResolvedT9Syllable = selectedT9Syllable
        barState = .localComposing(display: result.segmentedDisplay, candidates: result.candidates)
    }

    private func commitBestOrRawBeforePunctuation() {
        guard !composingRaw.isEmpty else { return }
        ensureComposingCandidatesUpToDate()
        if case .localComposing(_, let cands) = barState, !cands.isEmpty {
            commitLocalCandidate(at: 0)
            if !composingRaw.isEmpty { commitRawComposing() }
        } else {
            commitRawComposing()
        }
    }

    private func clearComposing(preserveAdaptiveUndo: Bool = false) {
        queryGeneration &+= 1
        composingRaw = ""
        lastSegmentedDisplay = ""
        lastSegmentedRaw = ""
        lastResolvedComposingRaw = ""
        lastResolvedT9Syllable = nil
        inlineDocumentPinyin = ""
        t9Syllables = []
        selectedT9Syllable = nil
        if storesReady && !preserveAdaptiveUndo {
            AdaptiveHitTargetEngine.shared.discardPendingBuffer()
        }
        if case .localComposing = barState { barState = .idle }
        autoPauseTask?.cancel()
        preview?.task.cancel()
        preview = nil
        render()
    }

    private func handleSpaceKey() {
        if hasPendingAutoSpace {
            autoSpace = nil
            return
        }
        finalizeActiveAIFeedbackIfNeeded()
        if !composingRaw.isEmpty || !inlineDocumentPinyin.isEmpty {
            if !composingRaw.isEmpty {
                ensureComposingCandidatesUpToDate()
            }
            if case .localComposing(_, let cands) = barState, !cands.isEmpty {
                commitLocalCandidate(at: 0)
            } else if !composingRaw.isEmpty {
                commitRawComposing()
            } else {
                clearInlineDocumentCandidates()
                textDocumentProxy.insertText(" ")
            }
            return
        }
        if case .ready = barState { barState = .idle; render() }
        if !nextWordPredictions.isEmpty { nextWordPredictions = []; render() }
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        if !englishWordBuffer.isEmpty {
            if storesReady && !privateField {
                AdaptiveHitTargetEngine.shared.recordConfirmedCommit(
                    consumedLetterCount: nil,
                    canvasWidth: rootView.canvasWidth
                )
            }
            englishWordBuffer = ""
            syncAdaptivePredictionToCanvas()
        }
        textDocumentProxy.insertText(" ")
        // Native iOS behavior: Space on 123 / #+= auto-returns to letters
        if keyboardPage != .letters {
            keyboardPage = .letters
            render()
        }
        didEditText()
    }

    private func handleReturnKey() {
        finalizeActiveAIFeedbackIfNeeded()
        if !composingRaw.isEmpty {
            commitRawComposing()
            return
        }
        clearInlineDocumentCandidates()
        if case .ready = barState { barState = .idle; render() }
        if !nextWordPredictions.isEmpty { nextWordPredictions = []; render() }
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        if !englishWordBuffer.isEmpty {
            if storesReady && !privateField {
                AdaptiveHitTargetEngine.shared.recordConfirmedCommit(
                    consumedLetterCount: nil,
                    canvasWidth: rootView.canvasWidth
                )
            }
            englishWordBuffer = ""
            syncAdaptivePredictionToCanvas()
        }
        textDocumentProxy.insertText("\n")
        if keyboardPage != .letters {
            keyboardPage = .letters
            render()
        }
        didEditText()
    }

    private func handleDeleteBackward() {
        finalizeActiveAIFeedbackIfNeeded()
        let now = ProcessInfo.processInfo.systemUptime
        if !composingRaw.isEmpty {
            let prevRaw = composingRaw
            composingRaw.removeLast()
            selectedT9Syllable = nil
            if storesReady && !privateField && layoutMode == .qwerty26 {
                AdaptiveHitTargetEngine.shared.recordBackspace(
                    contextSignatureAfterDelete: currentAdaptiveContextSignature,
                    timestamp: now,
                    canvasWidth: rootView.canvasWidth
                )
            }
            if composingRaw.isEmpty {
                clearComposing(preserveAdaptiveUndo: true)
            } else {
                let optimistic = !storesReady ? composingRaw : LocalPinyinEngine.shared.quickIncrementalDisplay(
                    previousDisplay: lastSegmentedDisplay,
                    previousRaw: prevRaw,
                    newRaw: composingRaw,
                    scheme: ConfigStore.shared.config.pinyinScheme
                )
                lastSegmentedDisplay = optimistic
                lastSegmentedRaw = composingRaw
                rootView.updateComposingDisplayImmediately(optimistic)
                syncAdaptivePredictionToCanvas()
                scheduleAsyncLocalQuery()
                scheduleBackgroundAIHelpers()
            }
            return
        }
        if !englishWordBuffer.isEmpty {
            if storesReady && !privateField && layoutMode == .qwerty26 {
                AdaptiveHitTargetEngine.shared.recordBackspace(
                    contextSignatureAfterDelete: "en:\(englishWordBuffer.dropLast().lowercased())",
                    timestamp: now,
                    canvasWidth: rootView.canvasWidth
                )
            }
        }
        if case .ready = barState { barState = .idle; render() }
        if !privateField { misselectionTracker.recordBackspace() }
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
        textDocumentProxy.deleteBackward()
        didEditText()
    }

    private func handleDeleteWordSwipe() {
        finalizeActiveAIFeedbackIfNeeded()
        englishWordBuffer = ""
        if !composingRaw.isEmpty {
            clearComposing()
            return
        }
        if storesReady { AdaptiveHitTargetEngine.shared.discardPendingBuffer() }
        syncAdaptivePredictionToCanvas()
        clearInlineDocumentCandidates()
        if case .ready = barState { barState = .idle; render() }
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        guard !privateField, let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            if !privateField { misselectionTracker.recordBackspace() }
            suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
            textDocumentProxy.deleteBackward()
            return
        }
        var count = 0
        var sawNonSpace = false
        for ch in before.reversed() {
            if ch == "\n" || ch == "\r" { break }
            if ch.isWhitespace {
                if sawNonSpace { break }
            } else {
                sawNonSpace = true
            }
            count += 1
            if count >= 16 { break }
        }
        let deleteCount = max(1, count)
        misselectionTracker.recordBackspace(deletedCount: deleteCount)
        suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
        for _ in 0..<deleteCount {
            textDocumentProxy.deleteBackward()
        }
        didEditText()
    }

    private func moveCursor(by offset: Int) {
        guard offset != 0, composingRaw.isEmpty else { return }
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        autoSpace = nil
        textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
        if !isChineseMode { refreshEnglishInput() }
    }

    private static let autoReturnPunctuations: Set<String> = [
        "，", "。", "？", "！", "、", "；", "：", "“", "”", "（", "）", "【", "】", "《", "》",
        "……", "…", "—", "「", "」", "『", "』",
        ",", "?", "!", ";", "'", "\"", "’", "‘"
    ]

    private func shouldAutoReturnToLetters(after symbol: String) -> Bool {
        guard keyboardPage != .letters else { return false }
        // Digits 0-9 always stay on the 123 page so multi-digit numbers can be typed continuously
        if symbol.count == 1, let ch = symbol.first, ch >= "0" && ch <= "9" {
            return false
        }
        if Self.autoReturnPunctuations.contains(symbol) {
            return true
        }
        // English "." and ":" stay after digits (e.g. 3.14, 12:30), otherwise snap back to letters
        if symbol == "." || symbol == ":" {
            if let prev = lastDirectInsertedChar, prev >= "0" && prev <= "9" {
                return false
            }
            return true
        }
        return false
    }

    private func insertDirectText(_ text: String) {
        finalizeActiveAIFeedbackIfNeeded()
        if text.count == 1, let ch = text.first, ",.!?;:，。！？；：".contains(ch), hasPendingAutoSpace {
            textDocumentProxy.deleteBackward()
        }
        autoSpace = nil
        let wasComposing = !composingRaw.isEmpty
        if wasComposing { commitBestOrRawBeforePunctuation() }
        if !englishWordBuffer.isEmpty {
            if storesReady && !privateField {
                AdaptiveHitTargetEngine.shared.recordConfirmedCommit(
                    consumedLetterCount: nil,
                    canvasWidth: rootView.canvasWidth
                )
            }
            englishWordBuffer = ""
            syncAdaptivePredictionToCanvas()
        }
        clearInlineDocumentCandidates()
        misselectionTracker.reset()
        if storesReady { ConsecutivePhraseTracker.shared.resetChain() }
        if case .ready = barState { barState = .idle; render() }
        let shouldClearPreds = !nextWordPredictions.isEmpty
        if shouldClearPreds { nextWordPredictions = [] }
        let shouldReturn = shouldAutoReturnToLetters(after: text)
        if !wasComposing,
           useChinesePunctuation,
           ConfigStore.shared.config.enableAutoPairPunctuation,
           let pair = LocalPinyinEngine.autoPairPunctuation(for: text) {
            textDocumentProxy.insertText(pair)
            textDocumentProxy.adjustTextPosition(byCharacterOffset: -1)
            lastDirectInsertedChar = pair.first
        } else {
            textDocumentProxy.insertText(text)
            lastDirectInsertedChar = text.last
        }
        if shouldReturn {
            keyboardPage = .letters
            render()
        } else if shouldClearPreds {
            render()
        }
        didEditText()
    }

    // MARK: - Hardware-Keyboard Inline Pinyin Support

    private func syncInlineDocumentCandidatesIfNeeded() {
        guard composingRaw.isEmpty else { return }
        if case .loading = barState { return }
        if case .ready = barState { return }

        let config = ConfigStore.shared.config
        guard isChineseMode && config.enableLocalPinyin && !privateField else {
            clearInlineDocumentCandidates()
            return
        }
        guard let tail = trailingLowercasePinyinInDocument(), !tail.isEmpty else {
            clearInlineDocumentCandidates()
            return
        }
        let document = textDocumentProxy.documentIdentifier
        if inlineDocumentPinyin != tail || inlineDocumentID != document {
            clearInlineDocumentCandidates()
        }
        let prev = trailingCJKBefore(asciiTailLength: tail.count, maxChars: 12)
        let scheme = config.pinyinScheme
        let fuzzyOptions = config.fuzzyPinyinOptions
        let isPrivate = privateField
        queryGeneration &+= 1
        let gen = queryGeneration
        pinyinQueue.async { [weak self] in
            let startTime = CFAbsoluteTimeGetCurrent()
            let res = LocalPinyinEngine.shared.query(rawInput: tail, prevText: prev, scheme: scheme, fuzzyOptions: fuzzyOptions, dictionaryOnly: isPrivate)
            let latencyMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            if !isPrivate && config.permitsLearning([tail], context: prev) {
                let top1 = res.candidates.first?.text ?? ""
                let hadInitialsRecall = res.candidates.prefix(5).contains { $0.isPersonal }
                TypingMetricsStore.shared.recordCandidateGeneration(
                    code: tail,
                    prevText: prev,
                    top1: top1,
                    latencyMs: latencyMs,
                    hadInitialsRecall: hadInitialsRecall
                )
            }
            DispatchQueue.main.async {
                guard let self, self.queryGeneration == gen, self.composingRaw.isEmpty,
                      !self.privateField, self.isChineseMode,
                      self.textDocumentProxy.documentIdentifier == document else { return }
                if res.candidates.isEmpty {
                    self.clearInlineDocumentCandidates()
                } else {
                    self.inlineDocumentID = document
                    self.inlineDocumentPinyin = tail
                    self.barState = .localComposing(display: res.segmentedDisplay, candidates: res.candidates)
                    self.render()
                }
            }
        }
    }

    private func clearInlineDocumentCandidates() {
        if composingRaw.isEmpty { queryGeneration &+= 1 }
        inlineDocumentID = nil
        if !inlineDocumentPinyin.isEmpty {
            inlineDocumentPinyin = ""
            if case .localComposing = barState, composingRaw.isEmpty {
                barState = .idle
                render()
            }
        }
    }

    private func trailingLowercasePinyinInDocument() -> String? {
        guard textDocumentProxy.selectedText == nil,
              let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            return nil
        }
        let tail = ConfirmedLetterBoundary.lowercaseTail(before)
        if let pending = confirmedLetters?.pendingLetters(document: textDocumentProxy.documentIdentifier, tail: tail) {
            return pending.isEmpty ? nil : pending
        }
        confirmedLetters = nil
        return tail.isEmpty ? nil : tail
    }

    private func trailingCJKBefore(asciiTailLength: Int, maxChars: Int) -> String {
        guard let before = textDocumentProxy.documentContextBeforeInput, before.count > asciiTailLength else {
            return ""
        }
        let prefix = before.dropLast(asciiTailLength)
        var chars: [Character] = []
        for ch in prefix.reversed() {
            if isCJKCharacter(ch) {
                chars.append(ch)
                if chars.count >= maxChars { break }
            } else {
                break
            }
        }
        return String(chars.reversed())
    }

    // MARK: - Contextual Next-Word Prediction (Native iOS-style 联想候选)

    private var hasPendingAutoSpace: Bool {
        guard let autoSpace, !isChineseMode, !privateField,
              autoSpace.document == textDocumentProxy.documentIdentifier,
              textDocumentProxy.selectedText == nil else { return false }
        return textDocumentProxy.documentContextBeforeInput?.hasSuffix(autoSpace.suffix) == true
    }

    private func refreshEnglishInput() {
        guard !isChineseMode, !privateField else { return }
        let document = textDocumentProxy.documentIdentifier
        let context = textDocumentProxy.documentContextBeforeInput
        let before = context ?? ""
        if let marker = autoSpace, marker.document != document || !before.hasSuffix(marker.suffix) {
            autoSpace = nil
        }
        let prefix = textDocumentProxy.selectedText == nil ? LocalPinyinEngine.englishPrefix(before: before) : ""
        let previousShift = isShifted
        if !manualShift && !isCapsLocked {
            isShifted = ConfigStore.shared.config.englishAutoCapitalize
                && textDocumentProxy.autocapitalizationType != UITextAutocapitalizationType.none
                && ![.emailAddress, .URL, .asciiCapableNumberPad].contains(textDocumentProxy.keyboardType ?? .default)
                && LocalPinyinEngine.isSentenceStart(context, hasText: before.isEmpty && textDocumentProxy.hasText)
        }
        if englishWordBuffer == prefix && englishDocument == document {
            if previousShift != isShifted { render() }
            return
        }
        englishDocument = document
        englishWordBuffer = prefix
        predictionGeneration &+= 1
        let generation = predictionGeneration
        let hadPredictions = !nextWordPredictions.isEmpty
        nextWordPredictions = []
        if hadPredictions || previousShift != isShifted { render() }
        else { syncAdaptivePredictionToCanvas() }
        guard prefix.count >= 2 else { return }
        pinyinQueue.async { [weak self] in
            let words = LocalPinyinEngine.shared.englishCompletions(for: prefix)
            DispatchQueue.main.async {
                guard let self, !self.privateField, !self.isChineseMode,
                      self.predictionGeneration == generation,
                      self.englishDocument == document, self.englishWordBuffer == prefix else { return }
                self.nextWordPredictions = words
                self.render()
            }
        }
    }

    private func commitEnglishCompletion(_ word: String) {
        let document = textDocumentProxy.documentIdentifier
        guard !privateField, englishDocument == document, nextWordPredictions.contains(word),
              textDocumentProxy.selectedText == nil, !englishWordBuffer.isEmpty,
              let before = textDocumentProxy.documentContextBeforeInput,
              LocalPinyinEngine.englishPrefix(before: before) == englishWordBuffer else {
            refreshEnglishInput()
            return
        }
        let space = ConfigStore.shared.config.englishAutoSpace
            && (textDocumentProxy.documentContextAfterInput ?? "").isEmpty
        let insertion = word + (space ? " " : "")
        autoSpace = space ? (document, insertion) : nil
        AdaptiveHitTargetEngine.shared.recordConfirmedCommit(consumedLetterCount: nil, canvasWidth: rootView.canvasWidth)
        if insertion.hasPrefix(englishWordBuffer) {
            textDocumentProxy.insertText(String(insertion.dropFirst(englishWordBuffer.count)))
        } else {
            replaceInDocument(deleteCount: englishWordBuffer.count, newText: insertion)
        }
        didEditText()
    }

    private func scheduleNextWordPredictions(context: String? = nil) {
        if !isChineseMode {
            refreshEnglishInput()
            return
        }
        let cfg = ConfigStore.shared.config
        guard isChineseMode && cfg.enableLocalPinyin && !privateField && composingRaw.isEmpty && inlineDocumentPinyin.isEmpty else {
            predictionGeneration &+= 1
            if !nextWordPredictions.isEmpty {
                nextWordPredictions = []
                render()
            }
            return
        }
        if case .loading = barState { return }
        if case .ready = barState { return }

        let ctx = context ?? currentPrevCJKContext(maxChars: 12)
        guard !ctx.isEmpty else {
            predictionGeneration &+= 1
            if !nextWordPredictions.isEmpty {
                nextWordPredictions = []
                render()
            }
            return
        }

        predictionGeneration &+= 1
        let gen = predictionGeneration
        pinyinQueue.async { [weak self] in
            let preds = LocalPinyinEngine.shared.predictNextWords(after: ctx, limit: 8)
            DispatchQueue.main.async {
                guard let self,
                      self.predictionGeneration == gen,
                      self.composingRaw.isEmpty,
                      self.inlineDocumentPinyin.isEmpty else { return }
                if self.nextWordPredictions != preds {
                    self.nextWordPredictions = preds
                    self.render()
                }
            }
        }
    }

    private func commitNextWordPrediction(_ word: String) {
        guard !privateField, nextWordPredictions.contains(word) else { return }
        finalizeActiveAIFeedbackIfNeeded()
        playKeySound(.letter)
        hapticLight()

        if !isChineseMode {
            commitEnglishCompletion(word)
            return
        }
        let prevCtx = currentPrevCJKContext(maxChars: 12)
        suppressNextTextDidChangeResetUntil = ProcessInfo.processInfo.systemUptime + 0.15
        textDocumentProxy.insertText(word)

        let cfg = ConfigStore.shared.config
        if !privateField && cfg.enableLocalLearning && cfg.permitsLearning([word], context: prevCtx) {
            LocalLearningStore.shared.recordLocalCommit(
                code: "",
                text: word,
                rank: 1,
                prevText: String(prevCtx.suffix(6)),
                prevContext: prevCtx
            )
            TypingMetricsStore.shared.recordCommit(
                code: "",
                text: word,
                rank: 1,
                wasRecalled: false,
                wasLearned: true,
                savedKeystrokes: max(0, word.count * 2)
            )
        }

        cachedPrevCJKContext = String((prevCtx + word).suffix(12))
        scheduleNextWordPredictions(context: cachedPrevCJKContext)
        didEditText()
    }

    // MARK: - Adaptive Learning Commit & Candidate Control

    private func recordAdaptiveCommit(
        code: String,
        chosen: LocalCandidate,
        rank: Int,
        top1: String,
        prevContext: String,
        config cfg: TypeFlowConfig
    ) {
        guard !privateField,
              cfg.permitsLearning([code, chosen.text, top1], context: prevContext) else { return }

        let shortPrev = String(prevContext.suffix(6))

        if let signal = misselectionTracker.consumeCorrectionIfMatched(code: code, rightText: chosen.text) {
            Task { @MainActor in
                LearningSyncManager.shared.recordMisselect(
                    code: signal.code,
                    wrongText: signal.wrongText,
                    rightText: signal.rightText,
                    wrongRank: signal.wrongRank,
                    rightRank: rank,
                    prevText: signal.prevText,
                    config: cfg
                )
            }
            TypingMetricsStore.shared.recordQuickDeleteRetype(wasLearned: chosen.isPersonal)
            TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
        }

        Task { @MainActor in
            LearningSyncManager.shared.recordCommit(
                code: code,
                text: chosen.text,
                rank: rank,
                top1: top1,
                prevText: shortPrev,
                prevContext: prevContext,
                config: cfg
            )
        }

        misselectionTracker.recordCommit(code: code, text: chosen.text, rank: rank, prevText: shortPrev)

        let promoted = ConsecutivePhraseTracker.shared.recordCommit(code: code, text: chosen.text)
        for (phraseCode, phrase) in promoted {
            LocalLearningStore.shared.registerSpeculativePhrase(code: phraseCode, text: phrase)
        }

        let mode = TypingMetricsStore.classifyMode(code: code, text: chosen.text)
        let savedKeystrokes = mode == .initials ? max(0, chosen.text.count * 3 - code.count) : 0
        TypingMetricsStore.shared.recordCommit(
            code: code,
            text: chosen.text,
            rank: rank,
            wasRecalled: chosen.isPersonal,
            wasLearned: chosen.isPersonal,
            savedKeystrokes: savedKeystrokes
        )
    }

    private func activeCodeForCandidate(_ candidate: LocalCandidate) -> String {
        let raw = !composingRaw.isEmpty ? composingRaw : inlineDocumentPinyin
        guard !raw.isEmpty else { return "" }
        let consume = min(raw.count, max(1, candidate.consumedCount))
        let prefix = String(raw.prefix(consume))
        if prefix.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") }) {
            return prefix.lowercased()
        }
        if let syl = selectedT9Syllable, syl.count == consume {
            return syl.lowercased()
        }
        return ""
    }

    private func isLocalCandidatePinned(at index: Int) -> Bool {
        guard !privateField else { return false }
        guard case .localComposing(_, let candidates) = barState,
              candidates.indices.contains(index) else { return false }
        let candidate = candidates[index]
        let code = activeCodeForCandidate(candidate)
        guard !code.isEmpty else { return false }
        return LocalLearningStore.shared.isPinned(code: code, text: candidate.text)
    }

    private func handleCandidateControl(at index: Int, action: CandidateControlAction) {
        guard !privateField else { return }
        let cfg = ConfigStore.shared.config

        switch barState {
        case .localComposing(_, let candidates):
            guard candidates.indices.contains(index) else { return }
            let chosen = candidates[index]
            let code = activeCodeForCandidate(chosen)
            let prevCtx = currentPrevCJKContext(maxChars: 12)

            var syncOp = ""
            var syncCode = code
            var syncText = chosen.text
            var syncPrev = ""

            switch action {
            case .pin:
                guard !code.isEmpty else { return }
                LocalLearningStore.shared.pinLocal(code: code, text: chosen.text)
                syncOp = "pin"
            case .unpin:
                guard !code.isEmpty else { return }
                LocalLearningStore.shared.unpinLocal(code: code)
                syncOp = "unpin"
            case .demote:
                guard !code.isEmpty else { return }
                LocalLearningStore.shared.demoteLocal(code: code, text: chosen.text)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "demote"
            case .resetDefault:
                LocalLearningStore.shared.resetLocal(code: code, text: chosen.text)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "reset"
            case .blockContext:
                guard !prevCtx.isEmpty else { return }
                LocalLearningStore.shared.blockLocalContext(prevText: prevCtx, text: chosen.text)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "block_context"
                syncCode = ""
                syncPrev = prevCtx
            case .blockCode:
                let compact = LocalLearningStore.compactCode(code)
                if !compact.isEmpty {
                    LocalLearningStore.shared.blockLocalTerm("\(compact)\t\(chosen.text)")
                    syncCode = compact
                } else {
                    LocalLearningStore.shared.blockLocalTerm(chosen.text)
                    syncCode = ""
                }
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "block"
            case .blockWord:
                LocalLearningStore.shared.blockLocalTerm(chosen.text)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "block"
                syncCode = ""
            }

            if !composingRaw.isEmpty {
                scheduleAsyncLocalQuery()
            } else {
                syncInlineDocumentCandidatesIfNeeded()
            }

            if hasFullAccess && !privateField && !syncOp.isEmpty {
                let op = syncOp
                let c = syncCode
                let t = syncText
                let p = syncPrev
                Task { @MainActor in
                    await LearningSyncManager.shared.sendControl(op: op, code: c, text: t, prevText: p, config: cfg)
                }
            }

        case .idle:
            guard nextWordPredictions.indices.contains(index) else { return }
            let word = nextWordPredictions[index]
            let prevCtx = currentPrevCJKContext(maxChars: 12)

            var syncOp = ""
            var syncPrev = ""
            switch action {
            case .blockContext:
                guard !prevCtx.isEmpty else { return }
                LocalLearningStore.shared.blockLocalContext(prevText: prevCtx, text: word)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "block_context"
                syncPrev = prevCtx
            case .blockWord, .blockCode:
                LocalLearningStore.shared.blockLocalTerm(word)
                TypingMetricsStore.shared.recordLearnedCorrectionOrBlock()
                syncOp = "block"
            default:
                return
            }

            scheduleNextWordPredictions(context: prevCtx)

            if hasFullAccess && !privateField && !syncOp.isEmpty {
                let op = syncOp
                let p = syncPrev
                Task { @MainActor in
                    await LearningSyncManager.shared.sendControl(op: op, code: "", text: word, prevText: p, config: cfg)
                }
            }

        default:
            return
        }
    }

    // MARK: - Background Precompute & Auto Pause

    private func stopPreview(renderAfter: Bool = true) {
        preview?.task.cancel()
        preview = nil
        previewDocument = nil
        previewEnabled = false
        if renderAfter { render() }
    }

    private func togglePreview() {
        if previewEnabled {
            stopPreview()
        } else if hasFullAccess && !privateField {
            previewDocument = textDocumentProxy.documentIdentifier
            previewEnabled = true
            render()
            scheduleBackgroundAIHelpers()
        }
    }

    private func didEditText() {
        if !isChineseMode {
            manualShift = false
            refreshEnglishInput()
        }
        if activeTask != nil { cancelActiveAI() }
        scheduleBackgroundAIHelpers()
    }

    private func scheduleBackgroundAIHelpers() {
        preview?.task.cancel()
        preview = nil
        autoPauseTask?.cancel()
        autoPauseTask = nil

        let config = ConfigStore.shared.config
        let needPreview = previewEnabled && previewDocument == textDocumentProxy.documentIdentifier
        let needAutoPause = config.enableAutoPauseTrigger
        // Zero overhead when both background AI helpers are off!
        guard (needPreview || needAutoPause), hasFullAccess, !privateField else { return }

        let targetText: String?
        if !composingRaw.isEmpty {
            guard composingRaw.allSatisfy({ $0 >= "a" && $0 <= "z" }) else { return }
            targetText = composingRaw
        } else if textDocumentProxy.selectedText == nil,
                  let seg = grabSegment(for: .convert),
                  seg.text.utf8.allSatisfy({ (97...122).contains($0) }) {
            targetText = seg.text
        } else {
            targetText = nil
        }

        guard let text = targetText, (6...128).contains(text.count) else { return }
        let document = textDocumentProxy.documentIdentifier

        if needPreview {
            let task = Task { @MainActor [weak self] in
                try await Task.sleep(nanoseconds: 600_000_000)
                guard let self, self.hasFullAccess, self.textDocumentProxy.documentIdentifier == document,
                      !self.privateField,
                      self.currentConvertCandidateText() == text,
                      !LocalPrivacyRedactor.isSensitive(text: text, contextHint: self.textDocumentProxy.documentContextBeforeInput ?? "")
                else { throw CancellationError() }
                return try await HostClient.shared.streamTransform(input: text, action: .convert, config: config, client: "ios-keyboard") { _ in }
            }
            preview = (text, config, task)
        }

        if needAutoPause {
            let delayNs = UInt64(max(250, min(1500, config.autoPauseDelayMs)) * 1_000_000)
            autoPauseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, self.hasFullAccess, !self.privateField,
                      self.textDocumentProxy.documentIdentifier == document,
                      self.currentConvertCandidateText() == text else { return }
                self.triggerTransform(action: .convert)
            }
        }
    }

    private func currentConvertCandidateText() -> String? {
        if !composingRaw.isEmpty { return composingRaw }
        return grabSegment(for: .convert)?.text
    }

    // MARK: - AI Transform & Feedback Loop

    private func cancelActiveAI(renderAfter: Bool = true) {
        transformGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        barState = .idle
        if renderAfter { render() }
    }

    @MainActor
    private func triggerTransform(action: TransformAction) {
        isClipboardPanelOpen = false
        finalizeActiveAIFeedbackIfNeeded()
        autoPauseTask?.cancel()
        autoPauseTask = nil

        guard !privateField else { return }
        guard hasFullAccess else {
            barState = .error(message: "请在系统设置中为 TypeFlow 开启「允许完全访问」")
            render()
            return
        }

        transformGeneration &+= 1
        activeTask?.cancel()
        syncConfigFromStore()

        let fromComposing: Bool
        let grabbed: GrabbedSegment
        if action == .convert, !composingRaw.isEmpty {
            let text = (layoutMode == .t9 && composingRaw.allSatisfy { $0 >= "2" && $0 <= "9" })
                ? (selectedT9Syllable ?? composingRaw)
                : composingRaw
            fromComposing = true
            grabbed = GrabbedSegment(text: text, deleteCount: 0)
        } else if let seg = grabSegment(for: action) {
            fromComposing = false
            grabbed = seg
        } else {
            barState = .error(message: "未检测到可转换文本，请先输入拼音或选中文字")
            render()
            return
        }

        if LocalPrivacyRedactor.isSensitive(text: grabbed.text, contextHint: textDocumentProxy.documentContextBeforeInput ?? "") {
            barState = .error(message: "内容受本地隐私保护")
            render()
            return
        }

        let config = ConfigStore.shared.config
        let document = textDocumentProxy.documentIdentifier
        let triggerTime = ProcessInfo.processInfo.systemUptime
        let reusable = action == .convert && previewDocument == document && preview?.text == grabbed.text && preview?.config == config ? preview?.task : nil
        if reusable == nil { preview?.task.cancel() }
        preview = nil
        barState = .loading(action: action, preview: "")
        render()

        let generation = transformGeneration
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: HostStreamResult
                if let reusable {
                    result = try await reusable.value
                } else {
                    result = try await HostClient.shared.streamTransform(
                        input: grabbed.text,
                        action: action,
                        config: config,
                        client: "ios-keyboard",
                        trigger: triggerTime
                    ) { partials in
                        let first = partials.first ?? ""
                        Task { @MainActor in
                            guard !Task.isCancelled, !self.privateField, self.transformGeneration == generation,
                                  self.activeTask != nil, self.textDocumentProxy.documentIdentifier == document else { return }
                            self.barState = .loading(action: action, preview: first)
                            self.render()
                        }
                    }
                }
                guard !Task.isCancelled, !self.privateField, self.transformGeneration == generation,
                      self.textDocumentProxy.documentIdentifier == document,
                      let primary = result.candidates.first else { return }

                let stillMatches = fromComposing ? !self.composingRaw.isEmpty : (self.grabSegment(for: action)?.text == grabbed.text)
                guard stillMatches else { return }

                await MainActor.run {
                    guard !Task.isCancelled, !self.privateField, self.transformGeneration == generation else { return }
                    if fromComposing {
                        self.queryGeneration &+= 1
                        self.composingRaw = ""
                        self.t9Syllables = []
                        self.selectedT9Syllable = nil
                        self.textDocumentProxy.insertText(primary)
                    } else {
                        self.inlineDocumentPinyin = ""
                        self.replaceInDocument(deleteCount: grabbed.deleteCount, newText: primary)
                    }
                    self.originalText = grabbed.text
                    self.currentInsertedLength = primary.count
                    self.activeAIResult = result
                    self.activeAISelectedIndex = 0
                    self.feedbackSentForCurrentAI = false
                    self.barState = .ready(candidates: result.candidates, selectedIndex: 0, latencyMs: result.totalMs)
                    self.activeTask = nil
                    self.render()
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.activeTask = nil
                    self.barState = .error(message: error.localizedDescription)
                    self.render()
                }
            }
        }
    }

    @MainActor
    private func switchCandidate(to index: Int) {
        guard case .ready(let candidates, let currentIdx, let ms) = barState,
              index >= 0 && index < candidates.count,
              index != currentIdx else { return }

        let chosen = candidates[index]
        replaceInDocument(deleteCount: currentInsertedLength, newText: chosen)
        currentInsertedLength = chosen.count
        activeAISelectedIndex = index
        barState = .ready(candidates: candidates, selectedIndex: index, latencyMs: ms)
        render()
    }

    @MainActor
    private func revertActiveReplacement() {
        guard !originalText.isEmpty else { return }
        let original = originalText
        let result = activeAIResult
        let selectedIdx = activeAISelectedIndex
        let shouldReport = !feedbackSentForCurrentAI

        replaceInDocument(deleteCount: currentInsertedLength, newText: original)
        originalText = ""
        currentInsertedLength = 0
        barState = .idle
        activeAIResult = nil
        feedbackSentForCurrentAI = true
        render()

        if shouldReport, let result, hasFullAccess, !privateField {
            let committedAt = ProcessInfo.processInfo.systemUptime
            let cfg = ConfigStore.shared.config
            Task { @MainActor in
                await LearningSyncManager.shared.sendFeedback(
                    result: result, original: original, index: selectedIdx,
                    reverted: true, committedAt: committedAt, config: cfg
                )
            }
        }
    }

    private func finalizeActiveAIFeedbackIfNeeded() {
        guard !feedbackSentForCurrentAI, let result = activeAIResult, !originalText.isEmpty else { return }
        let original = originalText
        let selectedIdx = activeAISelectedIndex
        feedbackSentForCurrentAI = true
        activeAIResult = nil

        guard hasFullAccess, !privateField else { return }
        let committedAt = ProcessInfo.processInfo.systemUptime
        let cfg = ConfigStore.shared.config
        Task { @MainActor in
            await LearningSyncManager.shared.sendFeedback(
                result: result, original: original, index: selectedIdx,
                reverted: false, committedAt: committedAt, config: cfg
            )
        }
    }

    // MARK: - Document Helpers

    private func replaceInDocument(deleteCount: Int, newText: String) {
        for _ in 0..<deleteCount {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(newText)
    }

    private func currentPrevCJKContext(maxChars: Int = 12) -> String {
        if let before = textDocumentProxy.documentContextBeforeInput {
            if before.isEmpty {
                return String(cachedPrevCJKContext.suffix(maxChars))
            }
            return trailingCJKContext(maxChars: maxChars)
        }
        return String(cachedPrevCJKContext.suffix(maxChars))
    }

    private func trailingCJKContext(maxChars: Int) -> String {
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else { return "" }
        var chars: [Character] = []
        for ch in before.reversed() {
            if isCJKCharacter(ch) {
                chars.append(ch)
                if chars.count >= maxChars { break }
            } else {
                break
            }
        }
        return String(chars.reversed())
    }

    private struct GrabbedSegment {
        let text: String
        let deleteCount: Int
    }

    private func grabSegment(for action: TransformAction) -> GrabbedSegment? {
        if let selected = textDocumentProxy.selectedText,
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return GrabbedSegment(text: selected, deleteCount: 0)
        }
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else { return nil }
        let lineTail: String
        if let nl = before.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            lineTail = String(before[before.index(after: nl)...])
        } else {
            lineTail = before
        }
        if action == .convert {
            if let lastCJK = lineTail.lastIndex(where: { isCJKOrChinesePunct($0) }) {
                let tail = String(lineTail[lineTail.index(after: lastCJK)...])
                if !tail.trimmingCharacters(in: .whitespaces).isEmpty {
                    return GrabbedSegment(text: tail, deleteCount: tail.count)
                }
            }
        }
        guard !lineTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return GrabbedSegment(text: lineTail, deleteCount: lineTail.count)
    }

    private func isCJKCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    private func isCJKOrChinesePunct(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        return false
    }
}
