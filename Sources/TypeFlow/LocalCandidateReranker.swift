import Foundation

/// Ultra-fast (<0.1ms) in-memory candidate reranker combining synced personal
/// unigram selection preferences and context bigrams, plus immediate local updates.
public final class LocalCandidateReranker {
    public static let shared = LocalCandidateReranker()

    private struct CachePayload: Codable {
        var version: Int
        var unigramBoost: [String: [String: Double]]
        var contextBigrams: [String: [String: Double]]
        var syncedTombstones: [String: Int]?
        var localTombstones: [String: Int]?
        var localUnigrams: Scores?
        var localBigrams: Scores?
        var pinnedUnigrams: [String: String]?
        var localPins: [String: String]?
        var localPinTimes: [String: TimeInterval]?
        var speculativeUnigrams: [String: [String]]?
        var localSpeculative: [String: [String]]?
        var localSpeculativeTimes: [String: TimeInterval]?
        var demotedUnigrams: [String: [String: Double]]?
        var localDemotions: [String: [String: Double]]?
        var localDemotionTimes: [String: TimeInterval]?
        var shortTermUnigrams: [String: [String: Double]]?
        var localShortTerm: [String: [String: Double]]?
        var localShortTermTimes: [String: TimeInterval]?
        var contextNgrams: [String: [String: Double]]?
        var localContextNgrams: [String: [String: Double]]?
        var localContextNgramTimes: [String: TimeInterval]?
        var sceneUnigrams: [String: [String: [String: Double]]]?
        var localSceneUnigrams: [String: [String: [String: Double]]]?
        var localSceneTimes: [String: TimeInterval]?
        var mixedTerms: [String: [String: Double]]?
        var localMixedTerms: [String: [String: Double]]?
        var localMixedTimes: [String: TimeInterval]?
        var syncedResetStamps: [String: TimeInterval]?
        var localResetStamps: [String: TimeInterval]?
        var localUnigramTimes: [String: TimeInterval]?
        var localBigramTimes: [String: TimeInterval]?
        var blockedContexts: Set<String>?
    }

    private typealias Scores = [String: [String: Double]]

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
    private var localSceneUnigrams: [String: Scores] = [:]
    private var localSceneTimes: [String: TimeInterval] = [:]

    private var mixedTerms: Scores = [:]
    private var localMixedTerms: Scores = [:]
    private var localMixedTimes: [String: TimeInterval] = [:]

    private var syncedResetStamps: [String: TimeInterval] = [:]
    private var localResetStamps: [String: TimeInterval] = [:]
    private var blockedContexts: Set<String> = []

    private var index = PersonalPinyinIndex()
    private var exclusions: [String] = []
    private var cacheURL: URL

    private static let tombstoneLifetime = 90 * 86400
    private static let longHalfLifeSeconds: TimeInterval = 30.0 * 86400.0
    private static let shortHalfLifeSeconds: TimeInterval = 86400.0
    private static let demoteHalfLifeSeconds: TimeInterval = 14.0 * 86400.0

    private init() {
        let fm = FileManager.default
        let dir = AppEnvironment.dataDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheURL = dir.appendingPathComponent("learning-\(ConfigStore.shared.config.learningScope).json")
        configureExclusions(ConfigStore.shared.config.excludedLearningTerms)
        loadCache()
    }

    func configureExclusions(_ raw: String) {
        let terms = raw.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.lock()
        defer { lock.unlock() }
        guard terms != exclusions else { return }
        exclusions = terms
        rebuildIndexLocked()
    }

    private func excluded(_ value: String) -> Bool {
        guard !exclusions.isEmpty else { return false }
        let lower = value.lowercased()
        return exclusions.contains { lower.contains($0) }
    }

    init(cacheURL: URL) {
        self.cacheURL = cacheURL
        loadCache()
    }

    func selectScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = cacheURL.deletingLastPathComponent().appendingPathComponent("learning-\(scope).json")
        guard url != cacheURL else { return }
        cacheURL = url
        bundleVersion = 0
        unigramBoost = [:]
        contextBigrams = [:]
        localUnigrams = [:]
        localBigrams = [:]
        localUnigramTimes = [:]
        localBigramTimes = [:]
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
        localSceneUnigrams = [:]
        localSceneTimes = [:]
        mixedTerms = [:]
        localMixedTerms = [:]
        localMixedTimes = [:]
        syncedResetStamps = [:]
        localResetStamps = [:]
        blockedContexts = []
        index = PersonalPinyinIndex()
        syncedTombstones = [:]
        localTombstones = [:]
        loadCache()
    }

    public var currentVersion: Int {
        lock.lock()
        defer { lock.unlock() }
        return bundleVersion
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
            for (category, codeMap) in raw {
                let cleanCat = Self.normalizeCategory(category)
                guard !cleanCat.isEmpty else { continue }
                let parsed = Self.parseCodeScoreMap(codeMap)
                if !parsed.isEmpty {
                    out[cleanCat] = parsed
                }
            }
            return out
        }
        let parsedMixedTerms = rawMixedTerms.map { Self.parseCodeScoreMap($0) }

        lock.lock()
        guard version >= bundleVersion else { lock.unlock(); return }
        self.bundleVersion = version

        if let rawResetStamps {
            syncedResetStamps = rawResetStamps.reduce(into: [:]) { acc, pair in
                acc[pair.key] = TimeInterval(pair.value)
            }
        }

        if let tombstones {
            syncedTombstones = tombstones
        } else if let legacyDeletedIDs {
            // Legacy bundles omit deletion dates. Preserve first observation across refreshes.
            let nowInt = Int(now)
            syncedTombstones = legacyDeletedIDs.reduce(into: [:]) { entries, id in
                entries[id] = syncedTombstones[id] ?? nowInt
            }
        }
        // A local block remains authoritative until it is visible on the host. Then
        // a later host unblock must be able to clear it on this device as well.
        localTombstones = localTombstones.filter { (syncedTombstones[$0.key] ?? 0) < $0.value }
        pruneTombstonesLocked(now: now)
        rebuildBlockedContextsLocked()

        // Cross-device watermark reconciliation: prune stale local entries against newer resets/blocks.
        pruneLocalByWatermarksLocked(
            parsedPinned: parsedPinned,
            parsedDemoted: parsedDemoted,
            parsedUnigrams: parsedU,
            now: now
        )

        // Acknowledging a POST does not imply the next top-eight snapshot contains the
        // preference. Retire a local score only once the downloaded score covers it.
        let retiredUnigrams = Self.reconcile(&localUnigrams, times: &localUnigramTimes, with: parsedU, now: now, halfLife: Self.longHalfLifeSeconds)
        _ = Self.reconcile(&localBigrams, times: &localBigramTimes, with: parsedB, now: now, halfLife: Self.longHalfLifeSeconds)
        self.unigramBoost = parsedU
        self.contextBigrams = parsedB

        if let parsedPinned {
            self.pinnedUnigrams = parsedPinned
            for (code, text) in localPins {
                if parsedPinned[code] == text {
                    localPins.removeValue(forKey: code)
                    localPinTimes.removeValue(forKey: code)
                }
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
            for (cat, localMap) in localSceneUnigrams {
                var mutable = localMap
                let remoteMap = parsedSceneUnigrams[cat] ?? [:]
                for (code, scores) in mutable {
                    let remaining = scores.filter { text, value in
                        let key = "\(cat)\t\(code)\t\(text)"
                        let decayed = Self.decay(value, updatedAt: localSceneTimes[key], now: now, halfLife: Self.longHalfLifeSeconds)
                        let keep = (remoteMap[code]?[text] ?? 0) + 0.001 < decayed
                        if !keep { localSceneTimes.removeValue(forKey: key) }
                        return keep
                    }
                    mutable[code] = remaining.isEmpty ? nil : remaining
                }
                localSceneUnigrams[cat] = mutable.isEmpty ? nil : mutable
            }
            self.sceneUnigrams = parsedSceneUnigrams
        } else if !retiredUnigrams.isEmpty {
            for cat in Array(localSceneUnigrams.keys) {
                for (code, text) in retiredUnigrams {
                    localSceneUnigrams[cat]?[code]?[text] = nil
                    if localSceneUnigrams[cat]?[code]?.isEmpty == true {
                        localSceneUnigrams[cat]?.removeValue(forKey: code)
                    }
                    localSceneTimes.removeValue(forKey: "\(cat)\t\(code)\t\(text)")
                }
                if localSceneUnigrams[cat]?.isEmpty == true {
                    localSceneUnigrams.removeValue(forKey: cat)
                }
            }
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
        rebuildIndexLocked(now: now)
        saveCacheLocked()
        lock.unlock()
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
        for (code, text) in localPins {
            let key = "\(code)\t\(text)"
            let resetTs = effectiveResetTimestampLocked(keys: ["pin\t\(code)", key, text])
            if resetTs > 0 && (localPinTimes[code] ?? 0) <= resetTs {
                localPins.removeValue(forKey: code)
                localPinTimes.removeValue(forKey: code)
            }
        }

        // localSceneUnigrams
        for (cat, codeMap) in localSceneUnigrams {
            var mutableCodeMap = codeMap
            for (code, words) in mutableCodeMap {
                let remaining = words.filter { text, _ in
                    let ukey = "\(code)\t\(text)"
                    let skey = "\(cat)\t\(code)\t\(text)"
                    let resetTs = effectiveResetTimestampLocked(keys: [ukey, text])
                    if resetTs > 0 && (localSceneTimes[skey] ?? 0) <= resetTs {
                        localSceneTimes.removeValue(forKey: skey)
                        return false
                    }
                    return true
                }
                mutableCodeMap[code] = remaining.isEmpty ? nil : remaining
            }
            localSceneUnigrams[cat] = mutableCodeMap.isEmpty ? nil : mutableCodeMap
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
                if (parsedUnigrams[code]?[text] ?? 0) > 0.401 || parsedPinned?[code] == text {
                    localSpeculativeTimes.removeValue(forKey: key)
                    return false
                }
                return true
            }
            localSpeculative[code] = remaining.isEmpty ? nil : remaining
        }

        // localDemotions
        for (code, words) in localDemotions {
            let remaining = words.filter { text, _ in
                let key = "\(code)\t\(text)"
                if parsedPinned?[code] == text {
                    localDemotionTimes.removeValue(forKey: key)
                    return false
                }
                let hasRemoteDemotion = (parsedDemoted?[code]?[text] ?? 0) > 0
                if !hasRemoteDemotion {
                    let resetTs = effectiveResetTimestampLocked(keys: [key, text])
                    if resetTs > 0 && (localDemotionTimes[key] ?? 0) <= resetTs {
                        localDemotionTimes.removeValue(forKey: key)
                        return false
                    }
                }
                return true
            }
            localDemotions[code] = remaining.isEmpty ? nil : remaining
        }
    }

    /// Registers a derived/speculative phrase locally (e.g. from ConsecutivePhraseTracker).
    /// Speculative phrases may be recalled into slots 2..5 but never displace a non-speculative Top-1.
    public func registerSpeculativePhrase(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText]) else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        guard !excluded(cleanCode), !excluded(cleanText),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }

        // Already confirmed or pinned -> do not downgrade to speculative.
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

    /// Immediate local update after a non-sensitive commit so the user feels adaptation right away.
    public func recordLocalCommit(
        code: String,
        text: String,
        rank: Int,
        prevText: String,
        top1: String = "",
        prevContext: String = "",
        category: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTop1 = top1.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrevCtx = prevContext.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCat = Self.normalizeCategory(category)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff(now: now)
        guard !excluded(cleanCode), !excluded(cleanText), !excluded(cleanPrev),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }

        // Confirming an active commit promotes any speculative phrase out of speculative status.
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
            index.record(code: cleanCode, text: cleanText, score: updated)

            // Short-term hot boost (24h half-life)
            let shortDelta = rank > 1 ? 1.2 : 0.5
            let shortDecayed = decayedLocalScoreLocked(localShortTerm, times: localShortTermTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.shortHalfLifeSeconds)
            let shortBase = max(shortTermUnigrams[cleanCode]?[cleanText] ?? 0, shortDecayed)
            localShortTerm[cleanCode, default: [:]][cleanText] = min(6.0, shortBase + shortDelta)
            localShortTermTimes[ukey] = now

            // App-category scene preference (30d half-life)
            if !cleanCat.isEmpty {
                let skey = "\(cleanCat)\t\(cleanCode)\t\(cleanText)"
                let sceneDelta = rank > 1 ? 1.2 : 0.35
                let existingLocalScene = localSceneUnigrams[cleanCat]?[cleanCode]?[cleanText] ?? 0
                let decayedScene = existingLocalScene > 0
                    ? Self.decay(existingLocalScene, updatedAt: localSceneTimes[skey], now: now, halfLife: Self.longHalfLifeSeconds)
                    : 0
                let sceneBase = max(sceneUnigrams[cleanCat]?[cleanCode]?[cleanText] ?? 0, decayedScene)
                localSceneUnigrams[cleanCat, default: [:]][cleanCode, default: [:]][cleanText] = min(15.0, sceneBase + sceneDelta)
                localSceneTimes[skey] = now
            }

            // Mixed Chinese/ASCII term tracking
            if MixedInputHelper.isValidPersonalTerm(cleanText) && !Self.isPureCJK(cleanText) {
                let mixedDecayed = decayedLocalScoreLocked(localMixedTerms, times: localMixedTimes, key: cleanCode, text: cleanText, now: now, halfLife: Self.longHalfLifeSeconds)
                let mixedBase = max(mixedTerms[cleanCode]?[cleanText] ?? 0, mixedDecayed)
                localMixedTerms[cleanCode, default: [:]][cleanText] = min(30.0, max(updated, mixedBase + delta))
                localMixedTimes[ukey] = now
            }
        }

        // Homophone competition: gently nudge down skipped top1 when rank > 1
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

        // Context bigram (prevText -> text)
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
        let ctxTail = Self.trailingCJK(cleanPrevCtx, maxLength: 12)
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

    /// Negative feedback when the user quickly deletes a misselected candidate and picks the right one.
    public func recordLocalMisselect(
        code: String,
        wrongText: String,
        rightText: String,
        wrongRank: Int = 1,
        prevText: String = "",
        category: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanCode = Self.compactCode(code)
        let cleanWrong = wrongText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRight = rightText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCat = Self.normalizeCategory(category)
        guard !cleanCode.isEmpty, !cleanWrong.isEmpty, !cleanRight.isEmpty, cleanWrong != cleanRight else { return }

        lock.lock()
        defer { lock.unlock() }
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

        if !cleanCat.isEmpty {
            rollbackSceneLocked(category: cleanCat, code: cleanCode, text: cleanWrong, amount: rollback, now: now)
        } else {
            for cat in Array(localSceneUnigrams.keys) {
                rollbackSceneLocked(category: cat, code: cleanCode, text: cleanWrong, amount: rollback, now: now)
            }
        }

        if activePinLocked(for: cleanCode, cutoff: cutoff) != cleanWrong {
            let existingPen = max(
                demotedUnigrams[cleanCode]?[cleanWrong] ?? 0,
                decayedLocalScoreLocked(localDemotions, times: localDemotionTimes, key: cleanCode, text: cleanWrong, now: now, halfLife: Self.demoteHalfLifeSeconds)
            )
            localDemotions[cleanCode, default: [:]][cleanWrong] = min(4.5, existingPen + 1.5)
            localDemotionTimes[wKey] = now
        }

        // 2. Boost rightText (long-term + short-term + scene + mixed) and clear its demotion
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

            if !cleanCat.isEmpty {
                let skey = "\(cleanCat)\t\(cleanCode)\t\(cleanRight)"
                let existingLocalScene = localSceneUnigrams[cleanCat]?[cleanCode]?[cleanRight] ?? 0
                let decayedScene = existingLocalScene > 0
                    ? Self.decay(existingLocalScene, updatedAt: localSceneTimes[skey], now: now, halfLife: Self.longHalfLifeSeconds)
                    : 0
                let sceneBase = max(sceneUnigrams[cleanCat]?[cleanCode]?[cleanRight] ?? 0, decayedScene)
                localSceneUnigrams[cleanCat, default: [:]][cleanCode, default: [:]][cleanRight] = min(15.0, sceneBase + 1.5)
                localSceneTimes[skey] = now
            }

            if MixedInputHelper.isValidPersonalTerm(cleanRight) && !Self.isPureCJK(cleanRight) {
                let mixedDecayed = decayedLocalScoreLocked(localMixedTerms, times: localMixedTimes, key: cleanCode, text: cleanRight, now: now, halfLife: Self.longHalfLifeSeconds)
                let mixedBase = max(mixedTerms[cleanCode]?[cleanRight] ?? 0, mixedDecayed)
                localMixedTerms[cleanCode, default: [:]][cleanRight] = min(30.0, max(updated, mixedBase + 2.0))
                localMixedTimes[rKey] = now
            }
        }

        // 3. Adjust context bigrams (prevText -> wrong reduced, prevText -> right boosted)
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

        rebuildIndexLocked(now: now)
        saveCacheLocked()
    }

    // MARK: - Explicit Local Controls

    public func pinLocal(code: String, text: String, now: TimeInterval = Date().timeIntervalSince1970) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty, !cleanText.isEmpty,
              !LocalPrivacyRedactor.shouldDropEvent(fields: [cleanCode, cleanText]) else { return }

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
        rebuildIndexLocked(now: now)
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

        rebuildIndexLocked(now: now)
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

        // Scene unigrams
        for cat in Array(sceneUnigrams.keys) {
            var bucket = sceneUnigrams[cat] ?? [:]
            purgeSynced(&bucket)
            sceneUnigrams[cat] = bucket.isEmpty ? nil : bucket
        }
        for cat in Array(localSceneUnigrams.keys) {
            var bucket = localSceneUnigrams[cat] ?? [:]
            if !cleanCode.isEmpty {
                bucket[cleanCode]?[cleanText] = nil
                if bucket[cleanCode]?.isEmpty == true { bucket.removeValue(forKey: cleanCode) }
                localSceneTimes.removeValue(forKey: "\(cat)\t\(cleanCode)\t\(cleanText)")
            } else {
                for c in Array(bucket.keys) {
                    if bucket[c]?.removeValue(forKey: cleanText) != nil {
                        localSceneTimes.removeValue(forKey: "\(cat)\t\(c)\t\(cleanText)")
                    }
                    if bucket[c]?.isEmpty == true { bucket.removeValue(forKey: c) }
                }
            }
            localSceneUnigrams[cat] = bucket.isEmpty ? nil : bucket
        }

        // Speculative
        if !cleanCode.isEmpty {
            removeSpeculativeLocked(code: cleanCode, text: cleanText)
        } else {
            for c in Array(speculativeUnigrams.keys) { removeSpeculativeLocked(code: c, text: cleanText) }
            for c in Array(localSpeculative.keys) { removeSpeculativeLocked(code: c, text: cleanText) }
        }

        // Pins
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

        rebuildIndexLocked(now: now)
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
        lock.lock()
        defer { lock.unlock() }
        return activePinLocked(for: cleanCode, cutoff: Self.cutoff) == cleanText
    }

    public func isContextBlocked(prevText: String, text: String) -> Bool {
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty, !cleanText.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return isContextBlockedLocked(prevText: cleanPrev, text: cleanText)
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

    func blockLocalTerm(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        pruneTombstonesLocked(now: now)
        let timestamp = Int(now)
        localTombstones[text] = timestamp
        localResetStamps[text] = max(now, localResetStamps[text] ?? 0)
        removeBlockedBoostsLocked(now: now)
        rebuildIndexLocked(now: now)
        saveCacheLocked()
    }

    func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff)
    }

    // MARK: - Helpers

    private static var cutoff: Int { Int(Date().timeIntervalSince1970) - tombstoneLifetime }

    private static func cutoff(now: TimeInterval) -> Int { Int(now) - tombstoneLifetime }

    private static func decay(_ score: Double, updatedAt: TimeInterval?, now: TimeInterval, halfLife: TimeInterval) -> Double {
        guard let updatedAt, updatedAt > 0 else { return score }
        let dt = max(0, now - updatedAt)
        if dt <= 0 { return score }
        return score * pow(0.5, dt / halfLife)
    }

    private func decayedLocalScoreLocked(
        _ store: Scores,
        times: [String: TimeInterval],
        key: String,
        text: String,
        now: TimeInterval,
        halfLife: TimeInterval
    ) -> Double {
        guard let raw = store[key]?[text], raw > 0 else { return 0 }
        return Self.decay(raw, updatedAt: times["\(key)\t\(text)"], now: now, halfLife: halfLife)
    }

    private func decayedMapLocked(
        _ store: Scores,
        times: [String: TimeInterval],
        for key: String,
        now: TimeInterval,
        halfLife: TimeInterval
    ) -> [String: Double]? {
        guard let rawMap = store[key], !rawMap.isEmpty else { return nil }
        var out: [String: Double] = [:]
        for (text, value) in rawMap {
            let d = Self.decay(value, updatedAt: times["\(key)\t\(text)"], now: now, halfLife: halfLife)
            if d > 0.001 { out[text] = d }
        }
        return out.isEmpty ? nil : out
    }

    private func activePinLocked(for code: String, cutoff: Int) -> String? {
        if let local = localPins[code], !local.isEmpty {
            let pinTs = localPinTimes[code] ?? 0
            let resetTs = max(syncedResetStamps["pin\t\(code)"] ?? 0, localResetStamps["pin\t\(code)"] ?? 0)
            if pinTs > resetTs,
               !excluded(code), !excluded(local),
               !isBlockedLocked(code: code, text: local, cutoff: cutoff),
               !LocalPrivacyRedactor.isSensitive(text: local) {
                return local
            }
        }
        if let synced = pinnedUnigrams[code], !synced.isEmpty {
            if !excluded(code), !excluded(synced),
               !isBlockedLocked(code: code, text: synced, cutoff: cutoff),
               !LocalPrivacyRedactor.isSensitive(text: synced) {
                return synced
            }
        }
        return nil
    }

    private func isSpeculativeLocked(code: String, text: String, cutoff: Int, now: TimeInterval) -> Bool {
        let inSynced = speculativeUnigrams[code]?.contains(text) == true
        let inLocal = localSpeculative[code]?.contains(text) == true
        guard inSynced || inLocal else { return false }
        if activePinLocked(for: code, cutoff: cutoff) == text { return false }
        let localScore = decayedLocalScoreLocked(localUnigrams, times: localUnigramTimes, key: code, text: text, now: now, halfLife: Self.longHalfLifeSeconds)
        if localScore > 0.001 { return false }
        // Server emits derived phrases in both unigram_boost (score 0.4) and speculative_unigrams.
        // Only treat as confirmed if server unigram_boost exceeds the derived placeholder score.
        if (unigramBoost[code]?[text] ?? 0) > 0.401 { return false }
        return true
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

    private func rollbackSceneLocked(category: String, code: String, text: String, amount: Double, now: TimeInterval) {
        guard let existing = localSceneUnigrams[category]?[code]?[text] else { return }
        let skey = "\(category)\t\(code)\t\(text)"
        let decayed = Self.decay(existing, updatedAt: localSceneTimes[skey], now: now, halfLife: Self.longHalfLifeSeconds)
        let updated = max(0.0, decayed - amount)
        if updated <= 0.001 {
            localSceneUnigrams[category]?[code]?[text] = nil
            if localSceneUnigrams[category]?[code]?.isEmpty == true {
                localSceneUnigrams[category]?.removeValue(forKey: code)
            }
            if localSceneUnigrams[category]?.isEmpty == true {
                localSceneUnigrams.removeValue(forKey: category)
            }
            localSceneTimes.removeValue(forKey: skey)
        } else {
            localSceneUnigrams[category]?[code]?[text] = updated
            localSceneTimes[skey] = now
        }
    }

    private static func parseScore(_ raw: Any) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let value = num.doubleValue
        return value.isFinite ? value : nil
    }

    private static func compactCode(_ code: String) -> String {
        code.lowercased().filter { $0 >= "a" && $0 <= "z" }
    }

    private static func normalizeCategory(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "document" { return "doc" }
        return lower
    }

    private static func isPureCJK(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func trailingCJK(_ text: String, maxLength: Int = 12) -> String {
        guard !text.isEmpty, maxLength > 0 else { return "" }
        var scalars: [UnicodeScalar] = []
        for scalar in text.unicodeScalars.reversed() {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                scalars.append(scalar)
                if scalars.count == maxLength { break }
            } else {
                break
            }
        }
        guard !scalars.isEmpty else { return "" }
        return String(String.UnicodeScalarView(scalars.reversed()))
    }

    private static func contextBlockKey(prevText: String, text: String) -> String {
        "ctx\t\(prevText)\t\(text)"
    }

    private static func normalizeContextKey(_ raw: String) -> String? {
        if raw.hasPrefix("ctx\t") {
            let parts = raw.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty {
                return "ctx\t\(parts[1])\t\(parts[2])"
            }
            return nil
        }
        let parts = raw.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
            return "ctx\t\(parts[0])\t\(parts[1])"
        }
        return nil
    }

    private func isBlockedLocked(code: String, text: String, cutoff: Int) -> Bool {
        if (localTombstones[text] ?? 0) > cutoff || (syncedTombstones[text] ?? 0) > cutoff {
            return true
        }
        return !code.isEmpty && (syncedTombstones["\(code)\t\(text)"] ?? 0) > cutoff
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
        var next = Set<String>()
        for key in syncedTombstones.keys where key.hasPrefix("ctx\t") {
            if let norm = Self.normalizeContextKey(key) { next.insert(norm) }
        }
        for key in localTombstones.keys where key.hasPrefix("ctx\t") {
            if let norm = Self.normalizeContextKey(key) { next.insert(norm) }
        }
        blockedContexts = next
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
        for cat in Array(localSceneUnigrams.keys) {
            var bucket = localSceneUnigrams[cat] ?? [:]
            removeBlockedScoresLocked(&bucket, cutoff: cutoff)
            localSceneUnigrams[cat] = bucket.isEmpty ? nil : bucket
        }

        for (code, text) in Array(pinnedUnigrams) where isBlockedLocked(code: code, text: text, cutoff: cutoff) {
            pinnedUnigrams.removeValue(forKey: code)
        }
        for (code, text) in Array(localPins) where isBlockedLocked(code: code, text: text, cutoff: cutoff) {
            localPins.removeValue(forKey: code)
            localPinTimes.removeValue(forKey: code)
        }
        for (code, terms) in Array(speculativeUnigrams) {
            let remaining = terms.filter { !isBlockedLocked(code: code, text: $0, cutoff: cutoff) }
            speculativeUnigrams[code] = remaining.isEmpty ? nil : remaining
        }
        for (code, terms) in Array(localSpeculative) {
            let remaining = terms.filter { !isBlockedLocked(code: code, text: $0, cutoff: cutoff) }
            localSpeculative[code] = remaining.isEmpty ? nil : remaining
        }
    }

    private func removeBlockedScoresLocked(_ store: inout Scores, cutoff: Int) {
        for (code, boosts) in store {
            let remaining = boosts.filter { !isBlockedLocked(code: code, text: $0.key, cutoff: cutoff) }
            store[code] = remaining.isEmpty ? nil : remaining
        }
    }

    private func removeBlockedContextScoresLocked(_ store: inout Scores, cutoff: Int) {
        for (prev, boosts) in store {
            if isBlockedLocked(code: "", text: prev, cutoff: cutoff) {
                store[prev] = nil
                continue
            }
            let remaining = boosts.filter {
                !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff)
                    && !isContextBlockedLocked(prevText: prev, text: $0.key)
            }
            store[prev] = remaining.isEmpty ? nil : remaining
        }
    }

    /// Collects longest-match context scores across multi-word contextNgrams (12..2 CJK)
    /// and contextBigrams, strictly skipping blocked contexts and blocked terms.
    private func longestMatchContextLocked(
        prevText: String,
        prevContext: String,
        cutoff: Int,
        now: TimeInterval
    ) -> [String: Double] {
        var result: [String: Double] = [:]
        let cjkSource = prevContext.isEmpty ? prevText : prevContext
        let cjkTail = Self.trailingCJK(cjkSource, maxLength: 12)
        let cjkChars = Array(cjkTail)

        if cjkChars.count >= 2 {
            for len in stride(from: cjkChars.count, through: 2, by: -1) {
                let suffix = String(cjkChars.suffix(len))
                guard !excluded(suffix), !isBlockedLocked(code: "", text: suffix, cutoff: cutoff) else { continue }
                let ngramMap = Self.combined(
                    contextNgrams[suffix],
                    decayedMapLocked(localContextNgrams, times: localContextNgramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                if let ngramMap {
                    for (next, score) in ngramMap where result[next] == nil {
                        if !excluded(next),
                           !isBlockedLocked(code: "", text: next, cutoff: cutoff),
                           !isContextBlockedLocked(prevText: suffix, text: next) {
                            result[next] = score
                        }
                    }
                }
                let bigramMap = Self.combined(
                    contextBigrams[suffix],
                    decayedMapLocked(localBigrams, times: localBigramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                if let bigramMap {
                    for (next, score) in bigramMap where result[next] == nil {
                        if !excluded(next),
                           !isBlockedLocked(code: "", text: next, cutoff: cutoff),
                           !isContextBlockedLocked(prevText: suffix, text: next) {
                            result[next] = score
                        }
                    }
                }
            }
        }

        if !prevText.isEmpty && !excluded(prevText) && !isBlockedLocked(code: "", text: prevText, cutoff: cutoff) {
            let bigramMap = Self.combined(
                contextBigrams[prevText],
                decayedMapLocked(localBigrams, times: localBigramTimes, for: prevText, now: now, halfLife: Self.longHalfLifeSeconds)
            )
            if let bigramMap {
                for (next, score) in bigramMap where result[next] == nil {
                    if !excluded(next),
                       !isBlockedLocked(code: "", text: next, cutoff: cutoff),
                       !isContextBlockedLocked(prevText: prevText, text: next) {
                        result[next] = score
                    }
                }
            }
        }

        if let lastChar = cjkChars.last {
            let tail1 = String(lastChar)
            if tail1 != prevText && !excluded(tail1) && !isBlockedLocked(code: "", text: tail1, cutoff: cutoff) {
                let bigramMap = Self.combined(
                    contextBigrams[tail1],
                    decayedMapLocked(localBigrams, times: localBigramTimes, for: tail1, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                if let bigramMap {
                    for (next, score) in bigramMap where result[next] == nil {
                        if !excluded(next),
                           !isBlockedLocked(code: "", text: next, cutoff: cutoff),
                           !isContextBlockedLocked(prevText: tail1, text: next) {
                            result[next] = score
                        }
                    }
                }
            }
        }

        return result
    }

    // MARK: - Reranking & Predictions

    /// Reranks current page candidates in-memory and returns both reordered items and
    /// `indexMap[displayIndex] == originalRimeIndex`.
    public func rerank(
        candidates: [RimeCandidateItem],
        code: String,
        prevText: String,
        personalized: Bool = true,
        recallLimit: Int = 0,
        permitsTerm: (String) -> Bool = { _ in true },
        sceneBoost: ((String) -> Double)? = nil,
        prevContext: String = "",
        appCategory: String = "",
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (items: [RimeCandidateItem], indexMap: [Int]) {
        let cleanCode = Self.compactCode(code)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrevCtx = prevContext.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCat = Self.normalizeCategory(appCategory)

        lock.lock()
        let cutoff = Self.cutoff(now: now)
        let usePersonal = personalized && !excluded(cleanCode) && !excluded(cleanPrev)
        let activePin: String? = usePersonal ? activePinLocked(for: cleanCode, cutoff: cutoff) : nil

        var unigrams: [String: Double] = [:]
        if usePersonal {
            // Start with index matches (includes Han abbreviation matches)
            for (text, score) in index.matches(for: cleanCode) {
                if !isBlockedLocked(code: cleanCode, text: text, cutoff: cutoff) {
                    unigrams[text] = score
                }
            }
            // Refresh exact matches with time-decayed localUnigrams so stale local cache never overrides newer state
            let exactSynced = unigramBoost[cleanCode] ?? [:]
            let exactLocal = decayedMapLocked(localUnigrams, times: localUnigramTimes, for: cleanCode, now: now, halfLife: Self.longHalfLifeSeconds) ?? [:]
            for text in Set(localUnigrams[cleanCode]?.keys.map { $0 } ?? []) {
                let effective = max(exactSynced[text] ?? 0, exactLocal[text] ?? 0)
                if effective <= 0.001 {
                    unigrams.removeValue(forKey: text)
                } else if !isBlockedLocked(code: cleanCode, text: text, cutoff: cutoff) {
                    unigrams[text] = effective
                }
            }
        }

        let shortTermMap: [String: Double] = usePersonal
            ? (Self.combined(
                shortTermUnigrams[cleanCode],
                decayedMapLocked(localShortTerm, times: localShortTermTimes, for: cleanCode, now: now, halfLife: Self.shortHalfLifeSeconds)
            )?.filter { !excluded($0.key) && !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        let demotionMap: [String: Double] = usePersonal
            ? (Self.combined(
                demotedUnigrams[cleanCode],
                decayedMapLocked(localDemotions, times: localDemotionTimes, for: cleanCode, now: now, halfLife: Self.demoteHalfLifeSeconds)
            )?.filter { !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        let sceneMap: [String: Double]
        if usePersonal && !cleanCat.isEmpty {
            let localSceneForCode: [String: Double]? = localSceneUnigrams[cleanCat]?[cleanCode].flatMap { raw in
                var out: [String: Double] = [:]
                for (text, value) in raw {
                    let d = Self.decay(value, updatedAt: localSceneTimes["\(cleanCat)\t\(cleanCode)\t\(text)"], now: now, halfLife: Self.longHalfLifeSeconds)
                    if d > 0.001 { out[text] = d }
                }
                return out.isEmpty ? nil : out
            }
            sceneMap = Self.combined(sceneUnigrams[cleanCat]?[cleanCode], localSceneForCode)?
                .filter { !excluded($0.key) && !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:]
        } else {
            sceneMap = [:]
        }

        let mixedMap: [String: Double] = usePersonal
            ? (Self.combined(
                mixedTerms[cleanCode],
                decayedMapLocked(localMixedTerms, times: localMixedTimes, for: cleanCode, now: now, halfLife: Self.longHalfLifeSeconds)
            )?.filter { !excluded($0.key) && !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff) } ?? [:])
            : [:]

        let contextMap: [String: Double] = usePersonal
            ? longestMatchContextLocked(prevText: cleanPrev, prevContext: cleanPrevCtx, cutoff: cutoff, now: now)
            : [:]

        var speculativeSet = Set<String>()
        var speculativeOrdered: [String] = []
        if usePersonal {
            for term in (speculativeUnigrams[cleanCode] ?? []) + (localSpeculative[cleanCode] ?? []) {
                if !excluded(term),
                   !isBlockedLocked(code: cleanCode, text: term, cutoff: cutoff),
                   isSpeculativeLocked(code: cleanCode, text: term, cutoff: cutoff, now: now),
                   speculativeSet.insert(term).inserted {
                    speculativeOrdered.append(term)
                }
            }
        }

        var visible = candidates.enumerated().filter {
            !isBlockedLocked(code: cleanCode, text: $0.element.text, cutoff: cutoff)
        }
        lock.unlock()

        // Filter by permitsTerm and short-ASCII guard
        let permittedPin: String? = activePin.flatMap { permitsTerm($0) ? $0 : nil }
        let uMap = unigrams.filter { term, _ in
            guard permitsTerm(term) else { return false }
            if permittedPin != term && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: term) {
                return false
            }
            return true
        }
        let permittedMixed = mixedMap.filter { term, _ in
            guard permitsTerm(term) else { return false }
            if permittedPin != term && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: term) {
                return false
            }
            return true
        }

        // Inject active pin if missing
        if let pin = permittedPin, !visible.contains(where: { $0.element.text == pin }) {
            visible.append((-2, RimeCandidateItem(id: -2, text: pin, comment: "")))
        }

        // Build recall suggestions (personal unigrams + mixed terms + speculative terms)
        var recallCandidates: [String: Double] = [:]
        if cleanCode.count >= 2 && recallLimit > 0 {
            for (term, score) in uMap where term.count >= 2 && !speculativeSet.contains(term) {
                if (demotionMap[term] ?? 0) <= 0.001 || score > (demotionMap[term] ?? 0) {
                    recallCandidates[term] = max(recallCandidates[term] ?? 0, score)
                }
            }
            for (term, score) in permittedMixed where term.count >= 2 && !speculativeSet.contains(term) {
                if (demotionMap[term] ?? 0) <= 0.001 || score > (demotionMap[term] ?? 0) {
                    recallCandidates[term] = max(recallCandidates[term] ?? 0, score)
                }
            }
        }
        let bMapOrNil: [String: Double]? = contextMap.isEmpty ? nil : contextMap
        var suggested = cleanCode.count >= 2
            ? Self.suggestions(recallCandidates, context: bMapOrNil, limit: recallLimit)
            : []

        // Speculative terms may also be recalled up to recallLimit (placed in slots 2..5 via post-sort invariant)
        if cleanCode.count >= 2 && recallLimit > 0 {
            for term in speculativeOrdered where suggested.count < recallLimit {
                if term.count >= 2,
                   permitsTerm(term),
                   !(permittedPin != term && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: term)),
                   !suggested.contains(term) {
                    suggested.append(term)
                }
            }
        }

        let suggestedSet = Set(suggested)
        for term in suggested where !visible.contains(where: { $0.element.text == term }) {
            visible.append((-2, RimeCandidateItem(id: -2, text: term, comment: "")))
        }

        let initials = cleanCode.count >= 2 && cleanCode.allSatisfy { "bcdfghjklmnpqrstvwxyz".contains($0) }
        if permittedPin == nil && uMap.isEmpty && shortTermMap.isEmpty && demotionMap.isEmpty
            && sceneMap.isEmpty && permittedMixed.isEmpty && contextMap.isEmpty
            && speculativeSet.isEmpty && !initials && sceneBoost == nil {
            return (visible.map(\.element), visible.map(\.offset))
        }

        struct ScoredCandidate {
            let origIdx: Int
            let item: RimeCandidateItem
            let score: Double
            let context: Double
            let isPin: Bool
            let isSpec: Bool
        }

        let scored: [ScoredCandidate] = visible.map { idx, item in
            let text = item.text
            let isPin = (permittedPin == text)
            let isSpec = !isPin && speculativeSet.contains(text)
            let isRecalled = suggestedSet.contains(text)
            let shortGuarded = !isPin && MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: text)

            // Give recalled and already visible personal suggestions the same
            // starting position. Keep each native item's true selection index.
            let base = Double(candidates.count - (isRecalled ? 0 : idx))
            let allowed = usePersonal && !shortGuarded && permitsTerm(text)

            let uBoost = allowed ? max(uMap[text] ?? 0, permittedMixed[text] ?? 0) : 0
            // Stronger gradient boost curve so synced habits from other devices reliably take effect on page 1
            let effectiveU: Double = uBoost >= 1.2 ? min(12.0, uBoost * 1.45 + 0.8) : (uBoost >= 0.4 ? uBoost * 0.8 : 0.0)

            let shortScore = allowed ? (shortTermMap[text] ?? 0) : 0
            let effectiveShort: Double = shortScore >= 0.3 ? min(3.0, shortScore * 0.65) : 0.0

            let bAllowed = usePersonal && permitsTerm(text)
            let bBoost = bAllowed ? (contextMap[text] ?? 0) : 0
            let effectiveB: Double = bBoost >= 0.8 ? min(8.0, bBoost * 1.2) : 0.0

            let bundleScene = allowed ? (sceneMap[text] ?? 0) : 0
            let effectiveBundleScene: Double = bundleScene >= 0.5 ? min(4.0, bundleScene * 0.6) : 0.0
            let sessionScene = bAllowed ? (sceneBoost?(text) ?? 0) : 0

            let demotionPenalty = (!isPin && usePersonal) ? (demotionMap[text] ?? 0) : 0
            let penalty = demotionPenalty * 2.5

            let initialsBonus = (initials && text.count == cleanCode.count) ? 2.5 : 0
            let score = base + effectiveU + effectiveShort + effectiveB + effectiveBundleScene + sessionScene + initialsBonus - penalty
            let contextTie = (isRecalled && !isSpec && bBoost >= 0.8) ? bBoost : 0
            return ScoredCandidate(origIdx: idx, item: item, score: score, context: contextTie, isPin: isPin, isSpec: isSpec)
        }

        var sorted = scored.sorted { lhs, rhs in
            if lhs.isPin != rhs.isPin { return lhs.isPin }
            if lhs.context != rhs.context { return lhs.context > rhs.context }
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            if lhs.origIdx == -2 || rhs.origIdx == -2 {
                return lhs.origIdx != -2
            }
            return lhs.origIdx < rhs.origIdx
        }

        // Speculative auto-phrase anti-pollution invariant:
        // A speculative item MUST NEVER displace an existing non-speculative Top-1 candidate.
        if sorted.count >= 2, sorted[0].isSpec, !sorted[0].isPin,
           let firstNonSpecIdx = sorted.firstIndex(where: { !$0.isSpec }) {
            let promoted = sorted.remove(at: firstNonSpecIdx)
            sorted.insert(promoted, at: 0)
        }

        return (sorted.map(\.item), sorted.map(\.origIdx))
    }

    public func suggestedPersonalTerms(forCode code: String, prevText: String = "", limit: Int = 2) -> [String] {
        guard limit > 0 else { return [] }
        let cleanCode = Self.compactCode(code)
        let previous = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date().timeIntervalSince1970
        lock.lock()
        let cutoff = Self.cutoff(now: now)
        guard !excluded(cleanCode), !excluded(previous) else {
            lock.unlock()
            return []
        }
        let activePin = activePinLocked(for: cleanCode, cutoff: cutoff)
        var merged = index.matches(for: cleanCode).filter {
            !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff)
                && (activePin == $0.key || !MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: $0.key))
        }
        if let mixed = Self.combined(
            mixedTerms[cleanCode],
            decayedMapLocked(localMixedTerms, times: localMixedTimes, for: cleanCode, now: now, halfLife: Self.longHalfLifeSeconds)
        ) {
            for (term, score) in mixed where !excluded(term)
                && !isBlockedLocked(code: cleanCode, text: term, cutoff: cutoff)
                && (activePin == term || !MixedInputHelper.isShortASCIIGuarded(code: cleanCode, text: term)) {
                merged[term] = max(merged[term] ?? 0, score)
            }
        }
        let context = longestMatchContextLocked(prevText: previous, prevContext: previous, cutoff: cutoff, now: now)
        lock.unlock()
        return Self.suggestions(merged, context: context.isEmpty ? nil : context, limit: limit)
    }

    private static func suggestions(_ scores: [String: Double], context: [String: Double]?, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        return scores.filter { $0.value >= 0.4 }.sorted { lhs, rhs in
            let left = context?[lhs.key] ?? 0
            let right = context?[rhs.key] ?? 0
            if max(left, right) >= 0.8, left != right { return left > right }
            return lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
        }.prefix(limit).map(\.key)
    }

    public func topNextTerms(after prevText: String, limit: Int = 5, now: TimeInterval = Date().timeIntervalSince1970) -> [String] {
        guard limit > 0 else { return [] }
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty else { return [] }

        lock.lock()
        let cutoff = Self.cutoff(now: now)
        guard !excluded(cleanPrev), !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff) else {
            lock.unlock()
            return []
        }

        var results: [String] = []
        var seen = Set<String>()

        func collect(from map: [String: Double]?, suffix: String) {
            guard let map, !map.isEmpty, results.count < limit else { return }
            let filtered = map.filter { text, score in
                score >= 0.8
                    && !excluded(text)
                    && !isBlockedLocked(code: "", text: text, cutoff: cutoff)
                    && !isContextBlockedLocked(prevText: suffix, text: text)
                    && !isContextBlockedLocked(prevText: cleanPrev, text: text)
            }.sorted { lhs, rhs in
                if abs(lhs.value - rhs.value) > 0.001 {
                    return lhs.value > rhs.value
                }
                return lhs.key < rhs.key
            }
            for (term, _) in filtered {
                guard results.count < limit else { break }
                if seen.insert(term).inserted {
                    results.append(term)
                }
            }
        }

        let cjkTail = Self.trailingCJK(cleanPrev, maxLength: 12)
        let cjkChars = Array(cjkTail)
        var queried = Set<String>()

        if !cjkChars.isEmpty {
            for len in stride(from: cjkChars.count, through: 1, by: -1) {
                guard results.count < limit else { break }
                let suffix = String(cjkChars.suffix(len))
                queried.insert(suffix)
                guard !excluded(suffix), !isBlockedLocked(code: "", text: suffix, cutoff: cutoff) else { continue }
                if len >= 2 {
                    let ngramMerged = Self.combined(
                        contextNgrams[suffix],
                        decayedMapLocked(localContextNgrams, times: localContextNgramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                    )
                    collect(from: ngramMerged, suffix: suffix)
                }
                let bigramMerged = Self.combined(
                    contextBigrams[suffix],
                    decayedMapLocked(localBigrams, times: localBigramTimes, for: suffix, now: now, halfLife: Self.longHalfLifeSeconds)
                )
                collect(from: bigramMerged, suffix: suffix)
            }
        }

        if !queried.contains(cleanPrev) && results.count < limit {
            let bigramMerged = Self.combined(
                contextBigrams[cleanPrev],
                decayedMapLocked(localBigrams, times: localBigramTimes, for: cleanPrev, now: now, halfLife: Self.longHalfLifeSeconds)
            )
            collect(from: bigramMerged, suffix: cleanPrev)
        }

        lock.unlock()
        return results
    }

    private func rebuildIndexLocked(now: TimeInterval = Date().timeIntervalSince1970) {
        var scores = unigramBoost
        for (code, words) in localUnigrams {
            for (text, value) in words {
                let d = Self.decay(value, updatedAt: localUnigramTimes["\(code)\t\(text)"], now: now, halfLife: Self.longHalfLifeSeconds)
                if d > 0.001 {
                    scores[code, default: [:]][text] = max(scores[code]?[text] ?? 0, d)
                }
            }
        }
        if !exclusions.isEmpty {
            for (code, words) in scores {
                scores[code] = excluded(code) ? nil : words.filter { !excluded($0.key) }
            }
        }
        index.rebuild(scores)
    }

    public static func extractInitials(code: String, text: String) -> String? {
        PersonalPinyinIndex.initials(code: code, text: text)
    }

    private static func combined(_ remote: [String: Double]?, _ local: [String: Double]?) -> [String: Double]? {
        guard let local, let remote else { return local ?? remote }
        return remote.merging(local, uniquingKeysWith: max)
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data) else {
            return
        }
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
        self.localSceneUnigrams = payload.localSceneUnigrams ?? [:]
        self.localSceneTimes = payload.localSceneTimes ?? [:]
        self.mixedTerms = payload.mixedTerms ?? [:]
        self.localMixedTerms = payload.localMixedTerms ?? [:]
        self.localMixedTimes = payload.localMixedTimes ?? [:]
        self.syncedResetStamps = payload.syncedResetStamps ?? [:]
        self.localResetStamps = payload.localResetStamps ?? [:]

        var normalizedContexts = Set<String>()
        for raw in payload.blockedContexts ?? [] {
            if let norm = Self.normalizeContextKey(raw) {
                normalizedContexts.insert(norm)
            }
        }
        pruneTombstonesLocked()
        rebuildBlockedContextsLocked()
        blockedContexts.formUnion(normalizedContexts)
        removeBlockedBoostsLocked()
        rebuildIndexLocked()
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
            localSceneUnigrams: localSceneUnigrams,
            localSceneTimes: localSceneTimes,
            mixedTerms: mixedTerms,
            localMixedTerms: localMixedTerms,
            localMixedTimes: localMixedTimes,
            syncedResetStamps: syncedResetStamps,
            localResetStamps: localResetStamps,
            localUnigramTimes: localUnigramTimes,
            localBigramTimes: localBigramTimes,
            blockedContexts: blockedContexts
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
