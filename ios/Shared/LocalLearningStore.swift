import Foundation

public struct SyncedLexiconEntry: Codable, Identifiable, Equatable {
    public let id: String
    public let term: String
    public let pinyin: String
    public let weight: Int
    public let source: String
    public let note: String
    public let device_id: String?
    public let version: Int
    public let updated_at: Int?
}

public struct LocalCandidate: Equatable {
    public let text: String
    public let consumedCount: Int
    public let baseScore: Double
    public let isPersonal: Bool

    public init(text: String, consumedCount: Int, baseScore: Double, isPersonal: Bool = false) {
        self.text = text
        self.consumedCount = consumedCount
        self.baseScore = baseScore
        self.isPersonal = isPersonal
    }
}

/// Ultra-fast (<0.1ms) in-memory candidate reranker & personal lexicon cache for iOS.
/// Shares storage via App Group when available so TypeFlowApp and TypeFlowKeyboard stay aligned.
public final class LocalLearningStore {
    public static let shared = LocalLearningStore()

    private typealias Scores = [String: [String: Double]]

    private struct CachePayload: Codable {
        var version: Int
        var unigramBoost: Scores
        var contextBigrams: Scores
        var syncedTombstones: [String: Int]?
        var localTombstones: [String: Int]?
        var localUnigrams: Scores?
        var localBigrams: Scores?
        var personalEntries: [SyncedLexiconEntry]?
        var pinnedUnigrams: [String: String]?
        var localPins: [String: String]?
        var localPinTimes: [String: TimeInterval]?
        var speculativeUnigrams: [String: [String]]?
        var localSpeculative: [String: [String]]?
        var localSpeculativeTimes: [String: TimeInterval]?
        var demotedUnigrams: Scores?
        var localDemotions: Scores?
        var localDemotionTimes: [String: TimeInterval]?
        var shortTermUnigrams: Scores?
        var localShortTerm: Scores?
        var localShortTermTimes: [String: TimeInterval]?
        var contextNgrams: Scores?
        var localContextNgrams: Scores?
        var localContextNgramTimes: [String: TimeInterval]?
        var sceneUnigrams: [String: Scores]?
        var mixedTerms: Scores?
        var localMixedTerms: Scores?
        var localMixedTimes: [String: TimeInterval]?
        var syncedResetStamps: [String: TimeInterval]?
        var localResetStamps: [String: TimeInterval]?
        var localUnigramTimes: [String: TimeInterval]?
        var localBigramTimes: [String: TimeInterval]?
        var blockedContexts: [String]?
    }

    private let lock = NSLock()
    private var unigramBoost: Scores = [:]
    private var contextBigrams: Scores = [:]
    private var bundleVersion: Int = 0
    private var syncedTombstones: [String: Int] = [:]
    private var localTombstones: [String: Int] = [:]
    private var localUnigrams: Scores = [:]
    private var localBigrams: Scores = [:]
    private var localUnigramTimes: [String: TimeInterval] = [:]
    private var localBigramTimes: [String: TimeInterval] = [:]

    // P0/P1 continuous learning state
    private var pinnedUnigrams: [String: String] = [:]
    private var localPins: [String: String] = [:]
    private var localPinTimes: [String: TimeInterval] = [:]
    private var speculativeUnigrams: [String: [String]] = [:]
    private var localSpeculative: [String: [String]] = [:]
    private var localSpeculativeTimes: [String: TimeInterval] = [:]
    private var demotedUnigrams: Scores = [:]
    private var localDemotions: Scores = [:]
    private var localDemotionTimes: [String: TimeInterval] = [:]
    private var shortTermUnigrams: Scores = [:]
    private var localShortTerm: Scores = [:]
    private var localShortTermTimes: [String: TimeInterval] = [:]
    private var contextNgrams: Scores = [:]
    private var localContextNgrams: Scores = [:]
    private var localContextNgramTimes: [String: TimeInterval] = [:]
    private var sceneUnigrams: [String: Scores] = [:]
    private var mixedTerms: Scores = [:]
    private var localMixedTerms: Scores = [:]
    private var localMixedTimes: [String: TimeInterval] = [:]
    private var syncedResetStamps: [String: TimeInterval] = [:]
    private var localResetStamps: [String: TimeInterval] = [:]
    private var blockedContexts: Set<String> = []

    private var manualIndex = PersonalPinyinIndex()
    private var learnedIndex = PersonalPinyinIndex()
    private var learningEnabled: Bool
    private var exclusions: [String]
    private var personalEntriesList: [SyncedLexiconEntry] = []
    private var cacheURL: URL
    private var lastLoadedModDate: Date?

    private static let tombstoneLifetime = 90 * 86400
    private static let longHalfLifeSeconds: TimeInterval = 30.0 * 86400.0
    private static let shortHalfLifeSeconds: TimeInterval = 86400.0
    private static let demoteHalfLifeSeconds: TimeInterval = 14.0 * 86400.0

    private convenience init() {
        self.init(directory: ConfigStore.shared.sharedDataDirectory, config: ConfigStore.shared.config)
    }

    init(directory: URL, config: TypeFlowConfig) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cacheURL = directory.appendingPathComponent("learning-\(config.learningScope).json")
        learningEnabled = config.enableLocalLearning
        exclusions = TypeFlowConfig.parseList(config.excludedLearningTerms).map { $0.lowercased() }
        loadCacheLocked()
    }

    func configureLearning(_ config: TypeFlowConfig) {
        let terms = TypeFlowConfig.parseList(config.excludedLearningTerms).map { $0.lowercased() }
        lock.lock()
        defer { lock.unlock() }
        guard learningEnabled != config.enableLocalLearning || exclusions != terms else { return }
        learningEnabled = config.enableLocalLearning
        exclusions = terms
        rebuildPersonalIndexLocked(personalEntriesList)
    }

    private func excluded(_ value: String) -> Bool {
        guard !exclusions.isEmpty else { return false }
        let lower = value.lowercased()
        return exclusions.contains { lower.contains($0) }
    }

    func allowsLearning(code: String, context: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return learningEnabled && !excluded(code) && !excluded(context)
    }

    public func selectScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = cacheURL.deletingLastPathComponent().appendingPathComponent("learning-\(scope).json")
        if url == cacheURL {
            reloadIfChangedLocked()
            return
        }
        cacheURL = url
        lastLoadedModDate = nil
        resetMemoryLocked()
        loadCacheLocked()
    }

    public func reloadIfChanged() {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()
    }

    public var currentVersion: Int {
        lock.lock()
        defer { lock.unlock() }
        return bundleVersion
    }

    public var cachedPersonalEntries: [SyncedLexiconEntry] {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()
        return personalEntriesList
    }

    public func updatePersonalEntries(_ entries: [SyncedLexiconEntry]) {
        lock.lock()
        defer { lock.unlock() }
        rebuildPersonalIndexLocked(entries)
        saveCacheLocked()
    }

    public func personalTerms(forCompactCode code: String, allowLearning: Bool = true) -> [(term: String, weight: Int)] {
        let compact = Self.compactCode(code)
        guard !compact.isEmpty else { return [] }
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        let activePin = allowLearning && learningEnabled && !excluded(compact) ? activePinLocked(for: compact, cutoff: cutoff) : nil
        let manual = manualIndex.matches(for: compact)
        let learned = allowLearning && learningEnabled && !excluded(compact) ? learnedIndex.matches(for: compact) : [:]
        var results: [(String, Int)] = []
        for source in [manual, learned.filter { $0.value >= 0.4 && manual[$0.key] == nil }] {
            for (term, score) in source.sorted(by: Self.higherScore)
                where !isBlockedLocked(code: compact, text: term, cutoff: cutoff) {
                if activePin != term && MixedInputHelper.isShortASCIIGuarded(code: compact, text: term) && manual[term] == nil {
                    continue
                }
                results.append((term, Int(manual[term] ?? (score * 100))))
            }
        }
        return results
    }

    public func activePin(forCode code: String) -> String? {
        let compact = Self.compactCode(code)
        guard !compact.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        guard learningEnabled, !excluded(compact) else { return nil }
        return activePinLocked(for: compact, cutoff: Self.cutoff(now: now))
    }

    public func mixedTermsForCode(
        _ code: String,
        allowLearning: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [(term: String, score: Double)] {
        let compact = Self.compactCode(code)
        guard !compact.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard allowLearning && learningEnabled && !excluded(compact) else { return [] }
        let cutoff = Self.cutoff(now: now)
        let pin = activePinLocked(for: compact, cutoff: cutoff)
        let combined = Self.combined(
            mixedTerms[compact],
            decayedMapLocked(localMixedTerms, times: localMixedTimes, for: compact, now: now, halfLife: Self.longHalfLifeSeconds)
        ) ?? [:]
        return combined
            .filter { term, _ in
                !excluded(term)
                    && !isBlockedLocked(code: compact, text: term, cutoff: cutoff)
                    && (pin == term || !MixedInputHelper.isShortASCIIGuarded(code: compact, text: term))
            }
            .sorted(by: Self.higherScore)
            .map { ($0.key, $0.value) }
    }

    public func speculativeTerms(
        forCode code: String,
        allowLearning: Bool = true,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [String] {
        let compact = Self.compactCode(code)
        guard !compact.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard allowLearning && learningEnabled && !excluded(compact) else { return [] }
        let cutoff = Self.cutoff(now: now)
        let pin = activePinLocked(for: compact, cutoff: cutoff)
        var seen = Set<String>()
        var out: [String] = []
        for term in (speculativeUnigrams[compact] ?? []) + (localSpeculative[compact] ?? []) {
            if !excluded(term),
               !isBlockedLocked(code: compact, text: term, cutoff: cutoff),
               (pin == term || !MixedInputHelper.isShortASCIIGuarded(code: compact, text: term)),
               isSpeculativeLocked(code: compact, text: term, cutoff: cutoff, now: now),
               seen.insert(term).inserted {
                out.append(term)
            }
        }
        return out
    }

    private static func higherScore(_ lhs: (key: String, value: Double), _ rhs: (key: String, value: Double)) -> Bool {
        lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
    }

    public func applySyncedBundle(
        version: Int,
        unigramBoost rawUnigrams: [String: [[Any]]],
        contextBigrams rawBigrams: [String: [[Any]]],
        tombstones: [String: Int]? = nil,
        legacyDeletedIDs: [String]? = nil,
        pinnedUnigrams rawPinned: [String: String]? = nil,
        speculativeUnigrams rawSpeculative: [String: [String]]? = nil,
        demotedUnigrams rawDemoted: [String: [[Any]]]? = nil,
        resetStamps rawResetStamps: [String: Int]? = nil,
        shortTermUnigrams rawShortTerm: [String: [[Any]]]? = nil,
        contextNgrams rawContextNgrams: [String: [[Any]]]? = nil,
        sceneUnigrams rawSceneUnigrams: [String: [String: [[Any]]]]? = nil,
        mixedTerms rawMixedTerms: [String: [[Any]]]? = nil,
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let parsedU = Self.parseCodeScoreMap(rawUnigrams)
        let parsedB = Self.parseRawScoreMap(rawBigrams)
        let parsedPinned: [String: String]? = rawPinned.map { raw in
            var map: [String: String] = [:]
            for (code, text) in raw {
                let cleanCode = Self.compactCode(code)
                let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanCode.isEmpty && !cleanText.isEmpty {
                    map[cleanCode] = cleanText
                }
            }
            return map
        }
        let parsedSpeculative: [String: [String]]? = rawSpeculative.map { raw in
            var map: [String: [String]] = [:]
            for (code, terms) in raw {
                let cleanCode = Self.compactCode(code)
                guard !cleanCode.isEmpty else { continue }
                var seen = Set<String>()
                var list: [String] = []
                for term in terms {
                    let cleanText = term.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanText.isEmpty && seen.insert(cleanText).inserted {
                        list.append(cleanText)
                    }
                }
                if !list.isEmpty { map[cleanCode] = list }
            }
            return map
        }
        let parsedDemoted = rawDemoted.map { Self.parseCodeScoreMap($0) }
        let parsedShortTerm = rawShortTerm.map { Self.parseCodeScoreMap($0) }
        let parsedContextNgrams = rawContextNgrams.map { Self.parseRawScoreMap($0) }
        let parsedSceneUnigrams: [String: Scores]? = rawSceneUnigrams.map { raw in
            var out: [String: Scores] = [:]
            for (cat, codeMap) in raw {
                let cleanCat = cat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !cleanCat.isEmpty else { continue }
                let parsed = Self.parseCodeScoreMap(codeMap)
                if !parsed.isEmpty { out[cleanCat] = parsed }
            }
            return out
        }
        let parsedMixedTerms = rawMixedTerms.map { Self.parseCodeScoreMap($0) }

        lock.lock()
        defer { lock.unlock() }
        guard version >= bundleVersion else { return }
        self.bundleVersion = version

        if let rawResetStamps {
            syncedResetStamps = rawResetStamps.reduce(into: [:]) { acc, pair in
                acc[pair.key] = TimeInterval(pair.value)
            }
        }

        if let tombstones {
            syncedTombstones = tombstones
        } else if let legacyDeletedIDs {
            let nowInt = Int(now)
            syncedTombstones = legacyDeletedIDs.reduce(into: [:]) { acc, id in
                acc[id] = syncedTombstones[id] ?? nowInt
            }
        }
        localTombstones = localTombstones.filter { (syncedTombstones[$0.key] ?? 0) < $0.value }
        pruneTombstonesLocked(now: now)
        rebuildBlockedContextsLocked()

        // Cross-device watermark reconciliation: prune stale local entries against newer resets/blocks
        pruneLocalByWatermarksLocked(
            parsedPinned: parsedPinned,
            parsedDemoted: parsedDemoted,
            parsedUnigrams: parsedU,
            now: now
        )

        let retiredUnigrams = Self.reconcile(&localUnigrams, times: &localUnigramTimes, with: parsedU, now: now, halfLife: Self.longHalfLifeSeconds)
        _ = Self.reconcile(&localBigrams, times: &localBigramTimes, with: parsedB, now: now, halfLife: Self.longHalfLifeSeconds)
        self.unigramBoost = parsedU
        self.contextBigrams = parsedB

        if let parsedPinned {
            self.pinnedUnigrams = parsedPinned
            for (code, text) in localPins where parsedPinned[code] == text {
                localPins.removeValue(forKey: code)
                localPinTimes.removeValue(forKey: code)
            }
        }
        if let parsedSpeculative {
            self.speculativeUnigrams = parsedSpeculative
        }
        if let parsedDemoted {
            _ = Self.reconcile(&localDemotions, times: &localDemotionTimes, with: parsedDemoted, now: now, halfLife: Self.demoteHalfLifeSeconds)
            self.demotedUnigrams = parsedDemoted
        }
        if let parsedShortTerm {
            _ = Self.reconcile(&localShortTerm, times: &localShortTermTimes, with: parsedShortTerm, now: now, halfLife: Self.shortHalfLifeSeconds)
            self.shortTermUnigrams = parsedShortTerm
        } else if !retiredUnigrams.isEmpty {
            for (code, text) in retiredUnigrams {
                localShortTerm[code]?[text] = nil
                if localShortTerm[code]?.isEmpty == true { localShortTerm.removeValue(forKey: code) }
                localShortTermTimes.removeValue(forKey: "\(code)\t\(text)")
            }
        }
        if let parsedContextNgrams {
            _ = Self.reconcile(&localContextNgrams, times: &localContextNgramTimes, with: parsedContextNgrams, now: now, halfLife: Self.longHalfLifeSeconds)
            self.contextNgrams = parsedContextNgrams
        }
        if let parsedSceneUnigrams {
            self.sceneUnigrams = parsedSceneUnigrams
        }
        if let parsedMixedTerms {
            _ = Self.reconcile(&localMixedTerms, times: &localMixedTimes, with: parsedMixedTerms, now: now, halfLife: Self.longHalfLifeSeconds)
            self.mixedTerms = parsedMixedTerms
        } else if !retiredUnigrams.isEmpty {
            for (code, text) in retiredUnigrams {
                localMixedTerms[code]?[text] = nil
                if localMixedTerms[code]?.isEmpty == true { localMixedTerms.removeValue(forKey: code) }
                localMixedTimes.removeValue(forKey: "\(code)\t\(text)")
            }
        }

        removeBlockedBoostsLocked(now: now)
        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    // MARK: - Speculative Phrase Registration (P0 Anti-Pollution)

    public func registerSpeculativePhrase(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty,
              !LocalPrivacyRedactor.isSensitive(text: cleanCode),
              !LocalPrivacyRedactor.isSensitive(text: cleanText) else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        guard learningEnabled, !excluded(cleanCode), !excluded(cleanText),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }

        // Already pinned or confirmed -> do not downgrade to speculative.
        if activePinLocked(for: cleanCode, cutoff: cutoff) == cleanText { return }
        let localScore = decayedLocalScoreLocked(localUnigrams, times: localUnigramTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
        if localScore > 0.001 || (unigramBoost[cleanCode]?[cleanText] ?? 0) > 0.401 { return }

        var list = localSpeculative[cleanCode] ?? []
        if !list.contains(cleanText) {
            list.append(cleanText)
            localSpeculative[cleanCode] = list
        }
        localSpeculativeTimes["\(cleanCode)\t\(cleanText)"] = now
        saveCacheLocked()
    }

    public func isSpeculative(code: String, text: String) -> Bool {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty else { return false }
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        return isSpeculativeLocked(code: cleanCode, text: cleanText, cutoff: Self.cutoff(now: now), now: now)
    }

    // MARK: - Local Commit & Misselection Feedback

    public func recordLocalCommit(
        code: String,
        text: String,
        rank: Int,
        prevText: String,
        top1: String = "",
        prevContext: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = Self.trailingHan(prevText, maxLength: 6)
        let cleanTop1 = top1.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrevCtx = prevContext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        guard learningEnabled, !excluded(cleanCode), !excluded(cleanText), !excluded(cleanPrev),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }

        if !cleanCode.isEmpty {
            removeSpeculativeLocked(code: cleanCode, text: cleanText)
        }

        let isPinned = !cleanCode.isEmpty && activePinLocked(for: cleanCode, cutoff: cutoff) == cleanText
        let shortAsciiGuarded = !isPinned && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: cleanText)

        if !cleanCode.isEmpty && !shortAsciiGuarded {
            let ukey = "\(cleanCode)\t\(cleanText)"
            let delta = rank > 1 ? 1.5 : 0.5
            let localDecayed = decayedLocalScoreLocked(localUnigrams, times: localUnigramTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
            let base = max(unigramBoost[cleanCode]?[cleanText] ?? 0, localDecayed)
            let updated = min(30.0, base + delta)
            localUnigrams[cleanCode, default: [:]][cleanText] = updated
            localUnigramTimes[ukey] = now
            learnedIndex.record(code: cleanCode, text: cleanText, score: updated)

            // Short-term hot boost (24h half-life)
            let shortDelta = rank > 1 ? 1.2 : 0.5
            let shortDecayed = decayedLocalScoreLocked(localShortTerm, times: localShortTermTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.shortHalfLifeSeconds)
            let shortBase = max(shortTermUnigrams[cleanCode]?[cleanText] ?? 0, shortDecayed)
            localShortTerm[cleanCode, default: [:]][cleanText] = min(6.0, shortBase + shortDelta)
            localShortTermTimes[ukey] = now

            // Mixed CJK-English / brand term tracking
            if MixedInputHelper.isValidPersonalTerm(cleanText) && !Self.isPureCJK(cleanText) {
                let mixedDecayed = decayedLocalScoreLocked(localMixedTerms, times: localMixedTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
                let mixedBase = max(mixedTerms[cleanCode]?[cleanText] ?? 0, mixedDecayed)
                localMixedTerms[cleanCode, default: [:]][cleanText] = min(30.0, max(updated, mixedBase + delta))
                localMixedTimes[ukey] = now
            }
        }

        // Homophone competition: gently nudge skipped Top-1 when rank > 1
        if rank > 1, !cleanCode.isEmpty, !cleanTop1.isEmpty, cleanTop1 != cleanText,
           !shortAsciiGuarded,
           activePinLocked(for: cleanCode, cutoff: cutoff) != cleanTop1 {
            let t1Key = "\(cleanCode)\t\(cleanTop1)"
            if let existing = localUnigrams[cleanCode]?[cleanTop1] {
                let decayed = Self.decay(existing, updatedAt: localUnigramTimes[t1Key], now: now, halfLife: Self.longHalfLifeSeconds)
                let reduced = max(0.0, decayed - 0.35)
                if reduced <= 0.001 {
                    localUnigrams[cleanCode]?[cleanTop1] = nil
                    if localUnigrams[cleanCode]?.isEmpty == true { localUnigrams.removeValue(forKey: cleanCode) }
                    localUnigramTimes.removeValue(forKey: t1Key)
                } else {
                    localUnigrams[cleanCode]?[cleanTop1] = reduced
                    localUnigramTimes[t1Key] = now
                }
            }
            clearShortTermLocked(code: cleanCode, text: cleanTop1)
        }

        // Context bigram (up to 6 Han chars)
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && cleanText.count <= 6
            && !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff)
            && !isContextBlockedLocked(prevText: cleanPrev, text: cleanText) {
            let bkey = "\(cleanPrev)\t\(cleanText)"
            let localDecayed = decayedLocalScoreLocked(localBigrams, times: localBigramTimes, key: cleanPrev, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
            let base = max(contextBigrams[cleanPrev]?[cleanText] ?? 0, localDecayed)
            localBigrams[cleanPrev, default: [:]][cleanText] = min(30.0, base + 1.0)
            localBigramTimes[bkey] = now
        }

        // Multi-word context n-gram (2..12 CJK chars -> text)
        let ctxTail = Self.trailingHan(cleanPrevCtx, maxLength: 12)
        if (2...12).contains(ctxTail.unicodeScalars.count)
            && !excluded(ctxTail)
            && !isBlockedLocked(code: "", text: ctxTail, cutoff: cutoff)
            && !isContextBlockedLocked(prevText: ctxTail, text: cleanText) {
            let nkey = "\(ctxTail)\t\(cleanText)"
            let localDecayed = decayedLocalScoreLocked(localContextNgrams, times: localContextNgramTimes, key: ctxTail, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
            let base = max(contextNgrams[ctxTail]?[cleanText] ?? 0, localDecayed)
            localContextNgrams[ctxTail, default: [:]][cleanText] = min(30.0, base + 1.0)
            localContextNgramTimes[nkey] = now
        }

        saveCacheLocked()
    }

    public func recordLocalMisselect(
        code: String,
        wrongText: String,
        rightText: String,
        wrongRank: Int = 1,
        prevText: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanCode = Self.compactCode(code)
        let cleanWrong = wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRight = rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = Self.trailingHan(prevText, maxLength: 6)
        guard !cleanCode.isEmpty, !cleanWrong.isEmpty, !cleanRight.isEmpty, cleanWrong != cleanRight else { return }

        lock.lock()
        defer { lock.unlock() }
        guard learningEnabled else { return }
        let cutoff = Self.cutoff(now: now)

        // 1. Roll back wrongText boost and apply bounded demotion penalty
        let wKey = "\(cleanCode)\t\(cleanWrong)"
        let rollback = wrongRank == 1 ? 0.5 : 1.5
        if let existing = localUnigrams[cleanCode]?[cleanWrong] {
            let decayed = Self.decay(existing, updatedAt: localUnigramTimes[wKey], now: now, halfLife: Self.longHalfLifeSeconds)
            let updated = max(0.0, decayed - rollback)
            if updated <= 0.001 {
                localUnigrams[cleanCode]?[cleanWrong] = nil
                if localUnigrams[cleanCode]?.isEmpty == true { localUnigrams.removeValue(forKey: cleanCode) }
                localUnigramTimes.removeValue(forKey: wKey)
            } else {
                localUnigrams[cleanCode]?[cleanWrong] = updated
                localUnigramTimes[wKey] = now
            }
        }
        clearShortTermLocked(code: cleanCode, text: cleanWrong)
        removeSpeculativeLocked(code: cleanCode, text: cleanWrong)

        if activePinLocked(for: cleanCode, cutoff: cutoff) != cleanWrong {
            let existingPen = max(
                demotedUnigrams[cleanCode]?[cleanWrong] ?? 0,
                decayedLocalScoreLocked(localDemotions, times: localDemotionTimes, key: cleanCode, text: cleanWrong, now: now, halfLife: Self.demoteHalfLifeSeconds)
            )
            localDemotions[cleanCode, default: [:]][cleanWrong] = min(4.5, existingPen + 1.5)
            localDemotionTimes[wKey] = now
        }

        // 2. Boost rightText and clear its demotion
        let rightPinned = activePinLocked(for: cleanCode, cutoff: cutoff) == cleanRight
        let rightShortGuarded = !rightPinned && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: cleanRight)
        if !excluded(cleanCode), !excluded(cleanRight),
           !isBlockedLocked(code: cleanCode, text: cleanRight, cutoff: cutoff),
           !rightShortGuarded {
            let rKey = "\(cleanCode)\t\(cleanRight)"
            clearDemotionLocked(code: cleanCode, text: cleanRight)
            removeSpeculativeLocked(code: cleanCode, text: cleanRight)

            let localDecayed = decayedLocalScoreLocked(localUnigrams, times: localUnigramTimes, key: cleanCode, text: cleanRight, now: now, halfLife: Self.longHalfLifeSeconds)
            let base = max(unigramBoost[cleanCode]?[cleanRight] ?? 0, localDecayed)
            let updated = min(30.0, base + 2.0)
            localUnigrams[cleanCode, default: [:]][cleanRight] = updated
            localUnigramTimes[rKey] = now

            let shortDecayed = decayedLocalScoreLocked(localShortTerm, times: localShortTermTimes, key: cleanCode, text: cleanRight, now: now, halfLife: Self.shortHalfLifeSeconds)
            let shortBase = max(shortTermUnigrams[cleanCode]?[cleanRight] ?? 0, shortDecayed)
            localShortTerm[cleanCode, default: [:]][cleanRight] = min(6.0, shortBase + 2.0)
            localShortTermTimes[rKey] = now

            if MixedInputHelper.isValidPersonalTerm(cleanRight) && !Self.isPureCJK(cleanRight) {
                let mixedDecayed = decayedLocalScoreLocked(localMixedTerms, times: localMixedTimes, key: cleanCode, text: cleanRight, now: now, halfLife: Self.longHalfLifeSeconds)
                let mixedBase = max(mixedTerms[cleanCode]?[cleanRight] ?? 0, mixedDecayed)
                localMixedTerms[cleanCode, default: [:]][cleanRight] = min(30.0, max(updated, mixedBase + 2.0))
                localMixedTimes[rKey] = now
            }
        }

        // 3. Adjust context bigrams
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && !excluded(cleanPrev)
            && !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff) {
            let bwKey = "\(cleanPrev)\t\(cleanWrong)"
            if let existing = localBigrams[cleanPrev]?[cleanWrong] {
                let decayed = Self.decay(existing, updatedAt: localBigramTimes[bwKey], now: now, halfLife: Self.longHalfLifeSeconds)
                let reduced = max(0.0, decayed - 0.8)
                if reduced <= 0.001 {
                    localBigrams[cleanPrev]?[cleanWrong] = nil
                    if localBigrams[cleanPrev]?.isEmpty == true { localBigrams.removeValue(forKey: cleanPrev) }
                    localBigramTimes.removeValue(forKey: bwKey)
                } else {
                    localBigrams[cleanPrev]?[cleanWrong] = reduced
                    localBigramTimes[bwKey] = now
                }
            }
            if let synced = contextBigrams[cleanPrev]?[cleanWrong] {
                let reduced = max(0.0, synced - 0.8)
                if reduced <= 0.001 {
                    contextBigrams[cleanPrev]?[cleanWrong] = nil
                    if contextBigrams[cleanPrev]?.isEmpty == true { contextBigrams.removeValue(forKey: cleanPrev) }
                } else {
                    contextBigrams[cleanPrev]?[cleanWrong] = reduced
                }
            }

            if cleanRight.count <= 6 && !excluded(cleanRight)
                && !isBlockedLocked(code: cleanCode, text: cleanRight, cutoff: cutoff)
                && !isContextBlockedLocked(prevText: cleanPrev, text: cleanRight) {
                let brKey = "\(cleanPrev)\t\(cleanRight)"
                let localDecayed = decayedLocalScoreLocked(localBigrams, times: localBigramTimes, key: cleanPrev, text: cleanRight, now: now, halfLife: Self.longHalfLifeSeconds)
                let base = max(contextBigrams[cleanPrev]?[cleanRight] ?? 0, localDecayed)
                localBigrams[cleanPrev, default: [:]][cleanRight] = min(30.0, base + 1.0)
                localBigramTimes[brKey] = now
            }
        }

        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    // MARK: - Explicit Controls (P0)

    public func pinLocal(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty,
              !LocalPrivacyRedactor.isSensitive(text: cleanCode),
              !LocalPrivacyRedactor.isSensitive(text: cleanText) else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        guard !excluded(cleanCode), !excluded(cleanText),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }

        let ukey = "\(cleanCode)\t\(cleanText)"
        if (localResetStamps["pin\t\(cleanCode)"] ?? 0) <= now {
            localResetStamps.removeValue(forKey: "pin\t\(cleanCode)")
        }
        if (localResetStamps[ukey] ?? 0) <= now {
            localResetStamps.removeValue(forKey: ukey)
        }
        localPins[cleanCode] = cleanText
        localPinTimes[cleanCode] = now
        clearDemotionLocked(code: cleanCode, text: cleanText)
        removeSpeculativeLocked(code: cleanCode, text: cleanText)
        saveCacheLocked()
    }

    public func unpinLocal(code: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        guard !cleanCode.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let oldLocal = localPins.removeValue(forKey: cleanCode)
        let oldSynced = pinnedUnigrams.removeValue(forKey: cleanCode)
        localPinTimes.removeValue(forKey: cleanCode)
        localResetStamps["pin\t\(cleanCode)"] = max(now, localResetStamps["pin\t\(cleanCode)"] ?? 0)

        if let text = oldLocal ?? oldSynced {
            let ukey = "\(cleanCode)\t\(text)"
            localResetStamps[ukey] = max(now, localResetStamps[ukey] ?? 0)
            localUnigrams[cleanCode]?[text] = nil
            if localUnigrams[cleanCode]?.isEmpty == true { localUnigrams.removeValue(forKey: cleanCode) }
            localUnigramTimes.removeValue(forKey: ukey)
            unigramBoost[cleanCode]?[text] = nil
            if unigramBoost[cleanCode]?.isEmpty == true { unigramBoost.removeValue(forKey: cleanCode) }
        }
        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    public func demoteLocal(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        let ukey = "\(cleanCode)\t\(cleanText)"

        if activePinLocked(for: cleanCode, cutoff: cutoff) == cleanText {
            localPins.removeValue(forKey: cleanCode)
            pinnedUnigrams.removeValue(forKey: cleanCode)
            localPinTimes.removeValue(forKey: cleanCode)
            localResetStamps["pin\t\(cleanCode)"] = max(now, localResetStamps["pin\t\(cleanCode)"] ?? 0)
        }

        if let existing = localUnigrams[cleanCode]?[cleanText] {
            let decayed = Self.decay(existing, updatedAt: localUnigramTimes[ukey], now: now, halfLife: Self.longHalfLifeSeconds)
            let reduced = decayed * 0.3
            if reduced <= 0.001 {
                localUnigrams[cleanCode]?[cleanText] = nil
                if localUnigrams[cleanCode]?.isEmpty == true { localUnigrams.removeValue(forKey: cleanCode) }
                localUnigramTimes.removeValue(forKey: ukey)
            } else {
                localUnigrams[cleanCode]?[cleanText] = reduced
                localUnigramTimes[ukey] = now
            }
        }
        if let synced = unigramBoost[cleanCode]?[cleanText] {
            let reduced = synced * 0.3
            if reduced <= 0.001 {
                unigramBoost[cleanCode]?[cleanText] = nil
                if unigramBoost[cleanCode]?.isEmpty == true { unigramBoost.removeValue(forKey: cleanCode) }
            } else {
                unigramBoost[cleanCode]?[cleanText] = reduced
            }
        }

        clearShortTermLocked(code: cleanCode, text: cleanText)
        removeSpeculativeLocked(code: cleanCode, text: cleanText)

        let existingPen = max(
            demotedUnigrams[cleanCode]?[cleanText] ?? 0,
            decayedLocalScoreLocked(localDemotions, times: localDemotionTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.demoteHalfLifeSeconds)
        )
        localDemotions[cleanCode, default: [:]][cleanText] = min(5.0, existingPen + 3.0)
        localDemotionTimes[ukey] = now
        localResetStamps[ukey] = max(now, localResetStamps[ukey] ?? 0)

        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    public func resetLocal(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        func purge(_ store: inout Scores, times: inout [String: TimeInterval]) {
            if !cleanCode.isEmpty {
                store[cleanCode]?[cleanText] = nil
                if store[cleanCode]?.isEmpty == true { store.removeValue(forKey: cleanCode) }
                times.removeValue(forKey: "\(cleanCode)\t\(cleanText)")
            } else {
                for c in Array(store.keys) {
                    if store[c]?.removeValue(forKey: cleanText) != nil {
                        times.removeValue(forKey: "\(c)\t\(cleanText)")
                    }
                    if store[c]?.isEmpty == true { store.removeValue(forKey: c) }
                }
            }
        }

        func purgeSynced(_ store: inout Scores) {
            if !cleanCode.isEmpty {
                store[cleanCode]?[cleanText] = nil
                if store[cleanCode]?.isEmpty == true { store.removeValue(forKey: cleanCode) }
            } else {
                for c in Array(store.keys) {
                    store[c]?.removeValue(forKey: cleanText)
                    if store[c]?.isEmpty == true { store.removeValue(forKey: c) }
                }
            }
        }

        purgeSynced(&unigramBoost)
        purge(&localUnigrams, times: &localUnigramTimes)
        purgeSynced(&shortTermUnigrams)
        purge(&localShortTerm, times: &localShortTermTimes)
        purgeSynced(&demotedUnigrams)
        purge(&localDemotions, times: &localDemotionTimes)
        purgeSynced(&mixedTerms)
        purge(&localMixedTerms, times: &localMixedTimes)

        for cat in Array(sceneUnigrams.keys) {
            var bucket = sceneUnigrams[cat] ?? [:]
            purgeSynced(&bucket)
            sceneUnigrams[cat] = bucket.isEmpty ? nil : bucket
        }

        if !cleanCode.isEmpty {
            removeSpeculativeLocked(code: cleanCode, text: cleanText)
        } else {
            for c in Array(speculativeUnigrams.keys) { removeSpeculativeLocked(code: c, text: cleanText) }
            for c in Array(localSpeculative.keys) { removeSpeculativeLocked(code: c, text: cleanText) }
        }

        for (pcode, ptext) in Array(localPins) where ptext == cleanText && (cleanCode.isEmpty || pcode == cleanCode) {
            localPins.removeValue(forKey: pcode)
            localPinTimes.removeValue(forKey: pcode)
            localResetStamps["pin\t\(pcode)"] = max(now, localResetStamps["pin\t\(pcode)"] ?? 0)
        }
        for (pcode, ptext) in Array(pinnedUnigrams) where ptext == cleanText && (cleanCode.isEmpty || pcode == cleanCode) {
            pinnedUnigrams.removeValue(forKey: pcode)
            localResetStamps["pin\t\(pcode)"] = max(now, localResetStamps["pin\t\(pcode)"] ?? 0)
        }

        let rkey = cleanCode.isEmpty ? cleanText : "\(cleanCode)\t\(cleanText)"
        localResetStamps[rkey] = max(now, localResetStamps[rkey] ?? 0)

        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    public func blockLocalContext(prevText: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty, !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        pruneTombstonesLocked(now: now)
        let ctxKey = Self.contextBlockKey(prevText: cleanPrev, text: cleanText)
        blockedContexts.insert(ctxKey)
        localTombstones[ctxKey] = Int(now)
        localResetStamps[ctxKey] = max(now, localResetStamps[ctxKey] ?? 0)

        let pairKey = "\(cleanPrev)\t\(cleanText)"
        contextBigrams[cleanPrev]?[cleanText] = nil
        if contextBigrams[cleanPrev]?.isEmpty == true { contextBigrams.removeValue(forKey: cleanPrev) }
        localBigrams[cleanPrev]?[cleanText] = nil
        if localBigrams[cleanPrev]?.isEmpty == true { localBigrams.removeValue(forKey: cleanPrev) }
        localBigramTimes.removeValue(forKey: pairKey)

        contextNgrams[cleanPrev]?[cleanText] = nil
        if contextNgrams[cleanPrev]?.isEmpty == true { contextNgrams.removeValue(forKey: cleanPrev) }
        localContextNgrams[cleanPrev]?[cleanText] = nil
        if localContextNgrams[cleanPrev]?.isEmpty == true { localContextNgrams.removeValue(forKey: cleanPrev) }
        localContextNgramTimes.removeValue(forKey: pairKey)

        saveCacheLocked()
    }

    public func isPinned(code: String, text: String) -> Bool {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty else { return false }
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        return activePinLocked(for: cleanCode, cutoff: Self.cutoff(now: now)) == cleanText
    }

    public func isContextBlocked(prevText: String, text: String) -> Bool {
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty, !cleanText.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return isContextBlockedLocked(prevText: cleanPrev, text: cleanText)
    }

    public func blockLocalTerm(_ text: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        pruneTombstonesLocked(now: now)
        localTombstones[text] = Int(now)
        localResetStamps[text] = max(now, localResetStamps[text] ?? 0)
        removeBlockedBoostsLocked(now: now)
        rebuildPersonalIndexLocked(personalEntriesList, now: now)
        saveCacheLocked()
    }

    static func trailingHan(_ context: String, maxLength: Int = 12) -> String {
        let tail = context.suffix(maxLength).reversed().prefix { ch in
            ch.unicodeScalars.count == 1 && (0x4E00...0x9FFF).contains(ch.unicodeScalars.first!.value)
        }
        return String(tail.reversed())
    }

    // Most specific context wins, even if an unrelated shorter suffix was used more often.
    private func contextMatchesLocked(
        _ context: String,
        cutoff: Int,
        now: TimeInterval,
        candidates: Set<String>? = nil
    ) -> [(term: String, score: Double)] {
        guard learningEnabled, !excluded(context) else { return [] }
        var suffix = Self.trailingHan(context, maxLength: 12)
        var matches: [(String, Double)] = []
        var seen = Set<String>()
        while !suffix.isEmpty {
            if !excluded(suffix) && !isBlockedLocked(code: "", text: suffix, cutoff: cutoff) {
                let ngramScores = Self.combined(
                    contextNgrams[suffix],
                    decayedMapLocked(localContextNgrams, times: localContextNgramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                let bigramScores = Self.combined(
                    contextBigrams[suffix],
                    decayedMapLocked(localBigrams, times: localBigramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                let merged = Self.combined(ngramScores, bigramScores)
                if let scores = merged {
                    for (term, score) in scores.sorted(by: Self.higherScore)
                        where score >= 0.8
                            && (candidates?.contains(term) ?? true)
                            && !excluded(term)
                            && !isBlockedLocked(code: "", text: term, cutoff: cutoff)
                            && !isContextBlockedLocked(prevText: suffix, text: term)
                            && seen.insert(term).inserted {
                        matches.append((term, score))
                    }
                }
            }
            if candidates != nil && !matches.isEmpty { break }
            suffix.removeFirst()
        }
        return matches
    }

    public func topNextTerms(
        after prevText: String,
        limit: Int = 8,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [String] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return contextMatchesLocked(prevText, cutoff: Self.cutoff(now: now), now: now)
            .prefix(limit).map(\.term)
    }

    public func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff(now: Date().timeIntervalSince1970))
    }

    public func rerank(
        candidates: [LocalCandidate],
        code: String,
        prevText: String,
        allowLearning: Bool = true,
        fullConsumeCount: Int? = nil,
        prevContext: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [LocalCandidate] {
        let cleanCode = Self.compactCode(code)
        let fullLength = fullConsumeCount ?? cleanCode.count
        let contextSource = prevContext.isEmpty ? prevText : prevContext

        lock.lock()
        let cutoff = Self.cutoff(now: now)
        let allowed = allowLearning && learningEnabled && !excluded(cleanCode) && !excluded(prevText) && !excluded(prevContext)
        let activePin: String? = allowed && !cleanCode.isEmpty ? activePinLocked(for: cleanCode, cutoff: cutoff) : nil

        var uMap: [String: Double] = allowed ? learnedIndex.matches(for: cleanCode) : [:]
        if allowed && !cleanCode.isEmpty {
            let exactSynced = unigramBoost[cleanCode] ?? [:]
            let exactLocal = decayedMapLocked(localUnigrams, times: localUnigramTimes, for: cleanCode, now: now, halfLife: Self.longHalfLifeSeconds) ?? [:]
            for text in Set(localUnigrams[cleanCode]?.keys.map { $0 } ?? []) {
                let effective = max(exactSynced[text] ?? 0, exactLocal[text] ?? 0)
                if effective <= 0.001 {
                    uMap.removeValue(forKey: text)
                } else if !isBlockedLocked(code: cleanCode, text: text, cutoff: cutoff) {
                    uMap[text] = effective
                }
            }
        }

        let shortTermMap: [String: Double] = allowed && !cleanCode.isEmpty
            ? (Self.combined(
                shortTermUnigrams[cleanCode],
                decayedMapLocked(localShortTerm, times: localShortTermTimes, for: cleanCode, now: now, halfLife: Self.shortHalfLifeSeconds)
            )?.filter { !excluded($0.key) && !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        let demotionMap: [String: Double] = allowed && !cleanCode.isEmpty
            ? (Self.combined(
                demotedUnigrams[cleanCode],
                decayedMapLocked(localDemotions, times: localDemotionTimes, for: cleanCode, now: now, halfLife: Self.demoteHalfLifeSeconds)
            )?.filter { !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        let mixedMap: [String: Double] = allowed && !cleanCode.isEmpty
            ? (Self.combined(
                mixedTerms[cleanCode],
                decayedMapLocked(localMixedTerms, times: localMixedTimes, for: cleanCode, now: now, halfLife: Self.longHalfLifeSeconds)
            )?.filter { !excluded($0.key) && !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        var speculativeSet = Set<String>()
        var speculativeOrdered: [String] = []
        if allowed && !cleanCode.isEmpty {
            for term in (speculativeUnigrams[cleanCode] ?? []) + (localSpeculative[cleanCode] ?? []) {
                if !excluded(term),
                   !isBlockedLocked(code: cleanCode, text: term, cutoff: cutoff),
                   isSpeculativeLocked(code: cleanCode, text: term, cutoff: cutoff, now: now),
                   speculativeSet.insert(term).inserted {
                    speculativeOrdered.append(term)
                }
            }
        }

        var visible = candidates.filter { !isBlockedLocked(code: cleanCode, text: $0.text, cutoff: cutoff) }

        // Inject active pin if missing
        if let pin = activePin, !visible.contains(where: { $0.text == pin }) {
            visible.append(LocalCandidate(text: pin, consumedCount: fullLength, baseScore: 150.0, isPersonal: true))
        }

        // Inject speculative candidates (capped to at most 2) if missing so they can appear in slots 2..5
        if allowed && cleanCode.count >= 2 {
            let maxBase = visible.map(\.baseScore).max() ?? 100.0
            var injectedSpec = 0
            for term in speculativeOrdered where injectedSpec < 2 {
                if !visible.contains(where: { $0.text == term })
                    && !(activePin != term && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: term)) {
                    visible.append(LocalCandidate(text: term, consumedCount: fullLength, baseScore: max(0.0, maxBase - 0.5), isPersonal: true))
                    injectedSpec += 1
                }
            }
        }

        let hasContext = allowed && !contextSource.isEmpty
            && (!contextBigrams.isEmpty || !localBigrams.isEmpty || !contextNgrams.isEmpty || !localContextNgrams.isEmpty)
        let matches = hasContext
            ? contextMatchesLocked(contextSource, cutoff: cutoff, now: now, candidates: Set(visible.map(\.text)))
            : []
        let bMap = Dictionary(uniqueKeysWithValues: matches.map { ($0.term, $0.score) })
        lock.unlock()

        struct ScoredItem {
            let idx: Int
            let item: LocalCandidate
            let score: Double
            let isPin: Bool
            let isSpec: Bool
        }

        let scored: [ScoredItem] = visible.enumerated().map { idx, item in
            let isPin = (activePin == item.text)
            let isSpec = !isPin && speculativeSet.contains(item.text)
            let shortGuarded = !isPin && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: item.text)

            let uBoost = (!shortGuarded && allowed) ? max(uMap[item.text] ?? 0.0, mixedMap[item.text] ?? 0.0) : 0.0
            let effectiveU: Double = uBoost >= 1.2 ? min(18.0, uBoost * 1.8 + 2.0) : (uBoost >= 0.4 ? uBoost * 1.0 : 0.0)

            let shortScore = (!shortGuarded && allowed) ? (shortTermMap[item.text] ?? 0.0) : 0.0
            let effectiveShort: Double = shortScore >= 0.3 ? min(3.0, shortScore * 0.65) : 0.0

            let bBoost = bMap[item.text] ?? 0.0
            let effectiveB: Double = bBoost >= 0.8 ? min(10.0, bBoost * 1.4) : 0.0

            let demotionPenalty = (!isPin && allowed) ? (demotionMap[item.text] ?? 0.0) : 0.0
            let penalty = demotionPenalty * 2.5

            let personalBonus = item.isPersonal ? 4.0 : 0.0
            let totalScore = item.baseScore + effectiveU + effectiveShort + effectiveB + personalBonus - penalty
            return ScoredItem(idx: idx, item: item, score: totalScore, isPin: isPin, isSpec: isSpec)
        }

        var sorted = scored.sorted { lhs, rhs in
            if lhs.isPin != rhs.isPin { return lhs.isPin }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.idx < rhs.idx
        }

        // Speculative auto-phrase anti-pollution invariant:
        // A speculative item MUST NEVER displace an existing non-speculative Top-1 candidate.
        if sorted.count >= 2, sorted[0].isSpec, !sorted[0].isPin,
           let firstNonSpecIdx = sorted.firstIndex(where: { !$0.isSpec }) {
            let promoted = sorted.remove(at: firstNonSpecIdx)
            sorted.insert(promoted, at: 0)
        }

        var ranked = sorted.map(\.item)
        guard !bMap.isEmpty else { return ranked }

        // Only permute existing full personal phrase slots (never displacing a pinned Top-1 or elevating speculative to Top-1).
        let slots = ranked.indices.filter { index in
            let item = ranked[index]
            if index == 0 && activePin == item.text { return false }
            if speculativeSet.contains(item.text) { return false }
            return item.isPersonal && item.consumedCount == fullLength && item.text.count > 1 && uMap[item.text] != nil
        }
        let preferred = slots.sorted { lhs, rhs in
            let left = bMap[ranked[lhs].text] ?? 0
            let right = bMap[ranked[rhs].text] ?? 0
            return left == right ? lhs < rhs : left > right
        }.map { ranked[$0] }
        for (slot, item) in zip(slots, preferred) { ranked[slot] = item }
        return ranked
    }

    // MARK: - Internal Helpers & Watermark Reconciliation

    private static func cutoff(now: TimeInterval) -> Int { Int(now) - tombstoneLifetime }

    private static func decay(_ score: Double, updatedAt: TimeInterval?, now: TimeInterval, halfLife: TimeInterval) -> Double {
        guard score > 0 else { return 0 }
        guard let updatedAt, updatedAt > 0, halfLife > 0 else { return score }
        let elapsed = max(0, now - updatedAt)
        return score * pow(0.5, elapsed / halfLife)
    }

    private func decayedLocalScoreLocked(
        _ store: Scores,
        times: [String: TimeInterval],
        key: String,
        text: String,
        now: TimeInterval,
        halfLife: TimeInterval
    ) -> Double {
        guard let raw = store[key]?[text] else { return 0 }
        return Self.decay(raw, updatedAt: times["\(key)\t\(text)"], now: now, halfLife: halfLife)
    }

    private func decayedMapLocked(
        _ store: Scores,
        times: [String: TimeInterval],
        for key: String,
        now: TimeInterval,
        halfLife: TimeInterval
    ) -> [String: Double]? {
        guard let raw = store[key], !raw.isEmpty else { return nil }
        var out: [String: Double] = [:]
        for (text, value) in raw {
            let decayed = Self.decay(value, updatedAt: times["\(key)\t\(text)"], now: now, halfLife: halfLife)
            if decayed > 0.001 {
                out[text] = decayed
            }
        }
        return out.isEmpty ? nil : out
    }

    private func activePinLocked(for code: String, cutoff: Int) -> String? {
        guard !code.isEmpty else { return nil }
        let candidate: String?
        if let localPin = localPins[code] {
            let localTs = localPinTimes[code] ?? 0
            let resetTs = effectiveResetTimestampLocked(keys: ["pin\t\(code)", "\(code)\t\(localPin)", localPin])
            if resetTs > 0 && localTs <= resetTs {
                candidate = pinnedUnigrams[code]
            } else {
                candidate = localPin
            }
        } else {
            candidate = pinnedUnigrams[code]
        }
        guard let text = candidate, !text.isEmpty,
              !excluded(text),
              !isBlockedLocked(code: code, text: text, cutoff: cutoff) else {
            return nil
        }
        return text
    }

    private func isSpeculativeLocked(code: String, text: String, cutoff: Int, now: TimeInterval) -> Bool {
        guard !code.isEmpty, !text.isEmpty else { return false }
        if activePinLocked(for: code, cutoff: cutoff) == text { return false }
        let localConfirmed = decayedLocalScoreLocked(localUnigrams, times: localUnigramTimes, key: code, text: text, now: now, halfLife: Self.longHalfLifeSeconds)
        if localConfirmed > 0.001 { return false }
        if (unigramBoost[code]?[text] ?? 0) > 0.401 { return false }
        let inSynced = speculativeUnigrams[code]?.contains(text) ?? false
        let inLocal = localSpeculative[code]?.contains(text) ?? false
        return inSynced || inLocal
    }

    private func removeSpeculativeLocked(code: String, text: String) {
        if var list = localSpeculative[code] {
            list.removeAll { $0 == text }
            localSpeculative[code] = list.isEmpty ? nil : list
        }
        localSpeculativeTimes.removeValue(forKey: "\(code)\t\(text)")
        if var list = speculativeUnigrams[code] {
            list.removeAll { $0 == text }
            speculativeUnigrams[code] = list.isEmpty ? nil : list
        }
    }

    private func clearShortTermLocked(code: String, text: String) {
        localShortTerm[code]?[text] = nil
        if localShortTerm[code]?.isEmpty == true { localShortTerm.removeValue(forKey: code) }
        localShortTermTimes.removeValue(forKey: "\(code)\t\(text)")
        shortTermUnigrams[code]?[text] = nil
        if shortTermUnigrams[code]?.isEmpty == true { shortTermUnigrams.removeValue(forKey: code) }
    }

    private func clearDemotionLocked(code: String, text: String) {
        localDemotions[code]?[text] = nil
        if localDemotions[code]?.isEmpty == true { localDemotions.removeValue(forKey: code) }
        localDemotionTimes.removeValue(forKey: "\(code)\t\(text)")
        demotedUnigrams[code]?[text] = nil
        if demotedUnigrams[code]?.isEmpty == true { demotedUnigrams.removeValue(forKey: code) }
    }

    public static func compactCode(_ code: String) -> String {
        code.lowercased().filter { $0 >= "a" && $0 <= "z" }
    }

    public static func extractInitials(pinyin: String, term: String) -> String? {
        PersonalPinyinIndex.initials(code: pinyin, text: term)
    }

    private static func isPureCJK(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func contextBlockKey(prevText: String, text: String) -> String {
        "ctx\t\(prevText)\t\(text)"
    }

    private static func normalizeContextKey(_ raw: String) -> String? {
        guard raw.hasPrefix("ctx\t") else { return nil }
        let parts = raw.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        return raw
    }

    private static func parseScore(_ raw: Any) -> Double? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return n.doubleValue
        }
        return nil
    }

    private static func parseCodeScoreMap(_ raw: [String: [[Any]]]) -> Scores {
        var parsed: Scores = [:]
        for (code, entries) in raw {
            let cleanCode = compactCode(code)
            guard !cleanCode.isEmpty else { continue }
            var map = parsed[cleanCode] ?? [:]
            for pair in entries where pair.count >= 2 {
                if let text = pair[0] as? String, let score = parseScore(pair[1]) {
                    map[text] = max(map[text] ?? score, score)
                }
            }
            if !map.isEmpty { parsed[cleanCode] = map }
        }
        return parsed
    }

    private static func parseRawScoreMap(_ raw: [String: [[Any]]]) -> Scores {
        var parsed: Scores = [:]
        for (key, entries) in raw {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let next = pair[0] as? String, let score = parseScore(pair[1]) {
                    map[next] = score
                }
            }
            if !map.isEmpty { parsed[key] = map }
        }
        return parsed
    }

    private static func combined(_ remote: [String: Double]?, _ local: [String: Double]?) -> [String: Double]? {
        guard let local, let remote else { return local ?? remote }
        return remote.merging(local, uniquingKeysWith: max)
    }

    @discardableResult
    private static func reconcile(
        _ local: inout Scores,
        times: inout [String: TimeInterval],
        with remote: Scores,
        now: TimeInterval,
        halfLife: TimeInterval
    ) -> [(String, String)] {
        var retired: [(String, String)] = []
        for (key, scores) in local {
            let remaining = scores.filter { text, value in
                let tkey = "\(key)\t\(text)"
                let decayed = decay(value, updatedAt: times[tkey], now: now, halfLife: halfLife)
                let keep = (remote[key]?[text] ?? 0) + 0.001 < decayed
                if !keep {
                    times.removeValue(forKey: tkey)
                    retired.append((key, text))
                }
                return keep
            }
            local[key] = remaining.isEmpty ? nil : remaining
        }
        return retired
    }

    private func effectiveResetTimestampLocked(keys: [String]) -> TimeInterval {
        var latest: TimeInterval = 0
        for key in keys where !key.isEmpty {
            if let ts = syncedResetStamps[key], ts > latest { latest = ts }
            if let ts = localResetStamps[key], ts > latest { latest = ts }
            if let ts = syncedTombstones[key], TimeInterval(ts) > latest { latest = TimeInterval(ts) }
            if let ts = localTombstones[key], TimeInterval(ts) > latest { latest = TimeInterval(ts) }
        }
        return latest
    }

    private func pruneLocalByWatermarksLocked(
        parsedPinned: [String: String]?,
        parsedDemoted: Scores?,
        parsedUnigrams: Scores,
        now: TimeInterval
    ) {
        let cutoff = TimeInterval(Int(now) - Self.tombstoneLifetime)
        syncedResetStamps = syncedResetStamps.filter { $0.value > cutoff }
        localResetStamps = localResetStamps.filter { key, ts in
            ts > cutoff && (syncedResetStamps[key] ?? 0) < ts
        }

        // localUnigrams
        for (code, words) in localUnigrams {
            let remaining = words.filter { text, _ in
                let key = "\(code)\t\(text)"
                let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                if resetTs > 0 && (localUnigramTimes[key] ?? 0) <= resetTs {
                    localUnigramTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localUnigrams[code] = remaining.isEmpty ? nil : remaining
        }

        // localShortTerm
        for (code, words) in localShortTerm {
            let remaining = words.filter { text, _ in
                let key = "\(code)\t\(text)"
                let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                if resetTs > 0 && (localShortTermTimes[key] ?? 0) <= resetTs {
                    localShortTermTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localShortTerm[code] = remaining.isEmpty ? nil : remaining
        }

        // localBigrams
        for (prev, words) in localBigrams {
            let remaining = words.filter { next, _ in
                let key = "\(prev)\t\(next)"
                let ctxKey = Self.contextBlockKey(prevText: prev, text: next)
                let resetTs = effectiveResetTimestampLocked(keys: [ctxKey, prev, next])
                if resetTs > 0 && (localBigramTimes[key] ?? 0) <= resetTs {
                    localBigramTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localBigrams[prev] = remaining.isEmpty ? nil : remaining
        }

        // localContextNgrams
        for (prev, words) in localContextNgrams {
            let remaining = words.filter { next, _ in
                let key = "\(prev)\t\(next)"
                let ctxKey = Self.contextBlockKey(prevText: prev, text: next)
                let resetTs = effectiveResetTimestampLocked(keys: [ctxKey, prev, next])
                if resetTs > 0 && (localContextNgramTimes[key] ?? 0) <= resetTs {
                    localContextNgramTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localContextNgrams[prev] = remaining.isEmpty ? nil : remaining
        }

        // localPins
        for (code, text) in Array(localPins) {
            let pinTs = localPinTimes[code] ?? 0
            let resetTs = effectiveResetTimestampLocked(keys: ["pin\t\(code)", "\(code)\t\(text)", text])
            if resetTs > 0 && pinTs <= resetTs {
                localPins.removeValue(forKey: code)
                localPinTimes.removeValue(forKey: code)
            } else if let remotePin = parsedPinned?[code], remotePin != text,
                      let remoteStamp = syncedResetStamps["pin\t\(code)"], pinTs <= remoteStamp {
                localPins.removeValue(forKey: code)
                localPinTimes.removeValue(forKey: code)
            }
        }

        // localMixedTerms
        for (code, words) in localMixedTerms {
            let remaining = words.filter { text, _ in
                let key = "\(code)\t\(text)"
                let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                if resetTs > 0 && (localMixedTimes[key] ?? 0) <= resetTs {
                    localMixedTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localMixedTerms[code] = remaining.isEmpty ? nil : remaining
        }

        // localSpeculative
        for (code, terms) in localSpeculative {
            let remaining = terms.filter { text in
                let key = "\(code)\t\(text)"
                let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                if resetTs > 0 && (localSpeculativeTimes[key] ?? 0) <= resetTs {
                    localSpeculativeTimes.removeValue(forKey: key)
                    return false
                }
                if (parsedUnigrams[code]?[text] ?? 0) > 0.401 {
                    localSpeculativeTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localSpeculative[code] = remaining.isEmpty ? nil : remaining
        }

        // localDemotions
        if parsedDemoted != nil {
            for (code, words) in localDemotions {
                let remaining = words.filter { text, _ in
                    let key = "\(code)\t\(text)"
                    let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                    if resetTs > 0 && (localDemotionTimes[key] ?? 0) <= resetTs {
                        localDemotionTimes.removeValue(forKey: key)
                        return false
                    }
                    return true
                }
                localDemotions[code] = remaining.isEmpty ? nil : remaining
            }
        }
    }

    private func isBlockedLocked(code: String, text: String, cutoff: Int) -> Bool {
        if (localTombstones[text] ?? 0) > cutoff || (syncedTombstones[text] ?? 0) > cutoff {
            return true
        }
        return !code.isEmpty && ((syncedTombstones["\(code)\t\(text)"] ?? 0) > cutoff || (localTombstones["\(code)\t\(text)"] ?? 0) > cutoff)
    }

    private func isContextBlockedLocked(prevText: String, text: String) -> Bool {
        blockedContexts.contains(Self.contextBlockKey(prevText: prevText, text: text))
    }

    private func pruneTombstonesLocked(now: TimeInterval = Date().timeIntervalSince1970) {
        let cutoff = Self.cutoff(now: now)
        syncedTombstones = syncedTombstones.filter { $0.value > cutoff }
        localTombstones = localTombstones.filter { $0.value > cutoff }
    }

    private func rebuildBlockedContextsLocked() {
        var rebuilt = Set<String>()
        for key in syncedTombstones.keys {
            if let norm = Self.normalizeContextKey(key) { rebuilt.insert(norm) }
        }
        for key in localTombstones.keys {
            if let norm = Self.normalizeContextKey(key) { rebuilt.insert(norm) }
        }
        blockedContexts = rebuilt
    }

    private func removeBlockedBoostsLocked(now: TimeInterval = Date().timeIntervalSince1970) {
        let cutoff = Self.cutoff(now: now)
        removeBlockedScoresLocked(&unigramBoost, cutoff: cutoff)
        removeBlockedScoresLocked(&localUnigrams, cutoff: cutoff)
        removeBlockedScoresLocked(&shortTermUnigrams, cutoff: cutoff)
        removeBlockedScoresLocked(&localShortTerm, cutoff: cutoff)
        removeBlockedScoresLocked(&demotedUnigrams, cutoff: cutoff)
        removeBlockedScoresLocked(&localDemotions, cutoff: cutoff)
        removeBlockedScoresLocked(&mixedTerms, cutoff: cutoff)
        removeBlockedScoresLocked(&localMixedTerms, cutoff: cutoff)
        removeBlockedContextScoresLocked(&contextBigrams, cutoff: cutoff)
        removeBlockedContextScoresLocked(&localBigrams, cutoff: cutoff)
        removeBlockedContextScoresLocked(&contextNgrams, cutoff: cutoff)
        removeBlockedContextScoresLocked(&localContextNgrams, cutoff: cutoff)

        for cat in Array(sceneUnigrams.keys) {
            var bucket = sceneUnigrams[cat] ?? [:]
            removeBlockedScoresLocked(&bucket, cutoff: cutoff)
            sceneUnigrams[cat] = bucket.isEmpty ? nil : bucket
        }

        for (code, text) in Array(pinnedUnigrams) where isBlockedLocked(code: code, text: text, cutoff: cutoff) {
            pinnedUnigrams.removeValue(forKey: code)
        }
        for (code, text) in Array(localPins) where isBlockedLocked(code: code, text: text, cutoff: cutoff) {
            localPins.removeValue(forKey: code)
            localPinTimes.removeValue(forKey: code)
        }
        for (code, list) in Array(speculativeUnigrams) {
            let kept = list.filter { !isBlockedLocked(code: code, text: $0, cutoff: cutoff) }
            speculativeUnigrams[code] = kept.isEmpty ? nil : kept
        }
        for (code, list) in Array(localSpeculative) {
            let kept = list.filter { !isBlockedLocked(code: code, text: $0, cutoff: cutoff) }
            localSpeculative[code] = kept.isEmpty ? nil : kept
        }
    }

    private func removeBlockedScoresLocked(_ u: inout Scores, cutoff: Int) {
        for (code, boosts) in u {
            let remaining = boosts.filter { !isBlockedLocked(code: Self.compactCode(code), text: $0.key, cutoff: cutoff) }
            u[code] = remaining.isEmpty ? nil : remaining
        }
    }

    private func removeBlockedContextScoresLocked(_ b: inout Scores, cutoff: Int) {
        for (prev, boosts) in b {
            if isBlockedLocked(code: "", text: prev, cutoff: cutoff) {
                b[prev] = nil
                continue
            }
            let remaining = boosts.filter {
                !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff)
                    && !isContextBlockedLocked(prevText: prev, text: $0.key)
            }
            b[prev] = remaining.isEmpty ? nil : remaining
        }
    }

    private func rebuildPersonalIndexLocked(_ entries: [SyncedLexiconEntry], now: TimeInterval = Date().timeIntervalSince1970) {
        let cutoff = Self.cutoff(now: now)
        personalEntriesList = entries.filter {
            !isBlockedLocked(code: Self.compactCode($0.pinyin), text: $0.term, cutoff: cutoff)
        }
        var manual: Scores = [:]
        var learned: Scores = [:]
        for entry in personalEntriesList {
            let code = Self.compactCode(entry.pinyin)
            let explicit = ["client_sync", "pinned", "user", "manual"].contains(entry.source)
            if explicit {
                manual[code, default: [:]][entry.term] = max(manual[code]?[entry.term] ?? 0, Double(entry.weight))
            }
            // Register manual spellings for reverse feedback without inventing usage.
            if learningEnabled && !excluded(code) && !excluded(entry.term) {
                let score = explicit ? 0 : max(0.4, Double(entry.weight) / 100)
                learned[code, default: [:]][entry.term] = max(learned[code]?[entry.term] ?? 0, score)
            }
        }
        if learningEnabled {
            for (code, terms) in unigramBoost where !excluded(Self.compactCode(code)) {
                for (term, score) in terms where !excluded(term) {
                    learned[code, default: [:]][term] = max(learned[code]?[term] ?? 0, score)
                }
            }
            for (code, terms) in localUnigrams where !excluded(Self.compactCode(code)) {
                for (term, score) in terms where !excluded(term) {
                    let decayed = Self.decay(score, updatedAt: localUnigramTimes["\(code)\t\(term)"], now: now, halfLife: Self.longHalfLifeSeconds)
                    if decayed > 0.001 {
                        learned[code, default: [:]][term] = max(learned[code]?[term] ?? 0, decayed)
                    }
                }
            }
        }
        manualIndex.rebuild(manual)
        learnedIndex.rebuild(learned)
    }

    private func resetMemoryLocked() {
        bundleVersion = 0
        unigramBoost = [:]
        contextBigrams = [:]
        localUnigrams = [:]
        localBigrams = [:]
        localUnigramTimes = [:]
        localBigramTimes = [:]
        syncedTombstones = [:]
        localTombstones = [:]
        pinnedUnigrams = [:]
        localPins = [:]
        localPinTimes = [:]
        speculativeUnigrams = [:]
        localSpeculative = [:]
        localSpeculativeTimes = [:]
        demotedUnigrams = [:]
        localDemotions = [:]
        localDemotionTimes = [:]
        shortTermUnigrams = [:]
        localShortTerm = [:]
        localShortTermTimes = [:]
        contextNgrams = [:]
        localContextNgrams = [:]
        localContextNgramTimes = [:]
        sceneUnigrams = [:]
        mixedTerms = [:]
        localMixedTerms = [:]
        localMixedTimes = [:]
        syncedResetStamps = [:]
        localResetStamps = [:]
        blockedContexts = []
        personalEntriesList = []
        manualIndex = PersonalPinyinIndex()
        learnedIndex = PersonalPinyinIndex()
    }

    private func reloadIfChangedLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
              let modDate = attrs[.modificationDate] as? Date else { return }
        if lastLoadedModDate == nil || modDate > lastLoadedModDate! {
            loadCacheLocked()
        }
    }

    private func loadCacheLocked() {
        guard let data = try? Data(contentsOf: cacheURL),
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data) else {
            return
        }
        let now = Date().timeIntervalSince1970
        self.bundleVersion = payload.version
        self.unigramBoost = payload.unigramBoost
        self.contextBigrams = payload.contextBigrams
        self.syncedTombstones = payload.syncedTombstones ?? [:]
        self.localTombstones = payload.localTombstones ?? [:]
        self.localUnigrams = payload.localUnigrams ?? [:]
        self.localBigrams = payload.localBigrams ?? [:]
        self.localUnigramTimes = payload.localUnigramTimes ?? [:]
        self.localBigramTimes = payload.localBigramTimes ?? [:]
        self.pinnedUnigrams = payload.pinnedUnigrams ?? [:]
        self.localPins = payload.localPins ?? [:]
        self.localPinTimes = payload.localPinTimes ?? [:]
        self.speculativeUnigrams = payload.speculativeUnigrams ?? [:]
        self.localSpeculative = payload.localSpeculative ?? [:]
        self.localSpeculativeTimes = payload.localSpeculativeTimes ?? [:]
        self.demotedUnigrams = payload.demotedUnigrams ?? [:]
        self.localDemotions = payload.localDemotions ?? [:]
        self.localDemotionTimes = payload.localDemotionTimes ?? [:]
        self.shortTermUnigrams = payload.shortTermUnigrams ?? [:]
        self.localShortTerm = payload.localShortTerm ?? [:]
        self.localShortTermTimes = payload.localShortTermTimes ?? [:]
        self.contextNgrams = payload.contextNgrams ?? [:]
        self.localContextNgrams = payload.localContextNgrams ?? [:]
        self.localContextNgramTimes = payload.localContextNgramTimes ?? [:]
        self.sceneUnigrams = payload.sceneUnigrams ?? [:]
        self.mixedTerms = payload.mixedTerms ?? [:]
        self.localMixedTerms = payload.localMixedTerms ?? [:]
        self.localMixedTimes = payload.localMixedTimes ?? [:]
        self.syncedResetStamps = payload.syncedResetStamps ?? [:]
        self.localResetStamps = payload.localResetStamps ?? [:]
        rebuildBlockedContextsLocked()
        if let savedCtx = payload.blockedContexts {
            for key in savedCtx {
                if let norm = Self.normalizeContextKey(key) {
                    blockedContexts.insert(norm)
                }
            }
        }
        pruneTombstonesLocked(now: now)
        removeBlockedBoostsLocked(now: now)
        rebuildPersonalIndexLocked(payload.personalEntries ?? [], now: now)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private func saveCacheLocked() {
        let payload = CachePayload(
            version: bundleVersion,
            unigramBoost: unigramBoost,
            contextBigrams: contextBigrams,
            syncedTombstones: syncedTombstones,
            localTombstones: localTombstones,
            localUnigrams: localUnigrams,
            localBigrams: localBigrams,
            personalEntries: personalEntriesList,
            pinnedUnigrams: pinnedUnigrams,
            localPins: localPins,
            localPinTimes: localPinTimes,
            speculativeUnigrams: speculativeUnigrams,
            localSpeculative: localSpeculative,
            localSpeculativeTimes: localSpeculativeTimes,
            demotedUnigrams: demotedUnigrams,
            localDemotions: localDemotions,
            localDemotionTimes: localDemotionTimes,
            shortTermUnigrams: shortTermUnigrams,
            localShortTerm: localShortTerm,
            localShortTermTimes: localShortTermTimes,
            contextNgrams: contextNgrams,
            localContextNgrams: localContextNgrams,
            localContextNgramTimes: localContextNgramTimes,
            sceneUnigrams: sceneUnigrams,
            mixedTerms: mixedTerms,
            localMixedTerms: localMixedTerms,
            localMixedTimes: localMixedTimes,
            syncedResetStamps: syncedResetStamps,
            localResetStamps: localResetStamps,
            localUnigramTimes: localUnigramTimes,
            localBigramTimes: localBigramTimes,
            blockedContexts: Array(blockedContexts).sorted()
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                lastLoadedModDate = modDate
            }
        }
    }
}
