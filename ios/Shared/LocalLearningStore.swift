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
    }

    private let lock = NSLock()
    private var unigramBoost: Scores = [:]
    private var contextBigrams: Scores = [:]
    private var bundleVersion: Int = 0
    private var syncedTombstones: [String: Int] = [:]
    private var localTombstones: [String: Int] = [:]
    private var localUnigrams: Scores = [:]
    private var localBigrams: Scores = [:]
    private var manualIndex = PersonalPinyinIndex()
    private var learnedIndex = PersonalPinyinIndex()
    private var learningEnabled: Bool
    private var exclusions: [String]
    private var personalEntriesList: [SyncedLexiconEntry] = []
    private var cacheURL: URL
    private var lastLoadedModDate: Date?
    private static let tombstoneLifetime = 90 * 86400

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
        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff
        let manual = manualIndex.matches(for: compact)
        let learned = allowLearning && learningEnabled && !excluded(compact) ? learnedIndex.matches(for: compact) : [:]
        var results: [(String, Int)] = []
        for source in [manual, learned.filter { $0.value >= 0.4 && manual[$0.key] == nil }] {
            for (term, score) in source.sorted(by: Self.higherScore)
                where !isBlockedLocked(code: compact, text: term, cutoff: cutoff) {
                results.append((term, Int(manual[term] ?? (score * 100))))
            }
        }
        return results
    }

    private static func higherScore(_ lhs: (key: String, value: Double), _ rhs: (key: String, value: Double)) -> Bool {
        lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
    }

    public func applySyncedBundle(
        version: Int,
        unigramBoost rawUnigrams: [String: [[Any]]],
        contextBigrams rawBigrams: [String: [[Any]]],
        tombstones: [String: Int]? = nil,
        legacyDeletedIDs: [String]? = nil
    ) {
        var parsedU: Scores = [:]
        for (code, entries) in rawUnigrams {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let text = pair[0] as? String, let score = (pair[1] as? NSNumber)?.doubleValue {
                    map[text] = score
                }
            }
            if !map.isEmpty { parsedU[code] = map }
        }

        var parsedB: Scores = [:]
        for (prev, entries) in rawBigrams {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let next = pair[0] as? String, let score = (pair[1] as? NSNumber)?.doubleValue {
                    map[next] = score
                }
            }
            if !map.isEmpty { parsedB[prev] = map }
        }

        lock.lock()
        defer { lock.unlock() }
        guard version >= bundleVersion else { return }
        self.bundleVersion = version
        Self.reconcile(&localUnigrams, with: parsedU)
        Self.reconcile(&localBigrams, with: parsedB)
        self.unigramBoost = parsedU
        self.contextBigrams = parsedB
        if let tombstones {
            syncedTombstones = tombstones
        } else if let legacyDeletedIDs {
            let now = Int(Date().timeIntervalSince1970)
            syncedTombstones = legacyDeletedIDs.reduce(into: [:]) { acc, id in
                acc[id] = syncedTombstones[id] ?? now
            }
        }
        localTombstones = localTombstones.filter { (syncedTombstones[$0.key] ?? 0) < $0.value }
        pruneTombstonesLocked()
        removeBlockedBoostsLocked()
        rebuildPersonalIndexLocked(personalEntriesList)
        saveCacheLocked()
    }

    public func recordLocalCommit(code: String, text: String, rank: Int, prevText: String) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = Self.trailingHan(prevText)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff
        guard learningEnabled, !excluded(cleanCode), !excluded(cleanText), !excluded(cleanPrev),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }
        if !cleanCode.isEmpty {
            let delta = rank > 1 ? 1.5 : 0.5
            let base = max(unigramBoost[cleanCode]?[cleanText] ?? 0, localUnigrams[cleanCode]?[cleanText] ?? 0)
            let updated = min(30, base + delta)
            localUnigrams[cleanCode, default: [:]][cleanText] = updated
            learnedIndex.record(code: cleanCode, text: cleanText, score: updated)
        }
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && cleanText.count <= 6
            && !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff) {
            let base = max(contextBigrams[cleanPrev]?[cleanText] ?? 0, localBigrams[cleanPrev]?[cleanText] ?? 0)
            localBigrams[cleanPrev, default: [:]][cleanText] = min(30, base + 1.0)
        }
        saveCacheLocked()
    }

    public func blockLocalTerm(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        pruneTombstonesLocked()
        localTombstones[text] = Int(Date().timeIntervalSince1970)
        removeBlockedBoostsLocked()
        rebuildPersonalIndexLocked(personalEntriesList)
        saveCacheLocked()
    }

    static func trailingHan(_ context: String) -> String {
        let tail = context.suffix(6).reversed().prefix { ch in
            ch.unicodeScalars.count == 1 && (0x4E00...0x9FFF).contains(ch.unicodeScalars.first!.value)
        }
        return String(tail.reversed())
    }

    // Most specific context wins, even if an unrelated shorter suffix was used more often.
    private func contextMatchesLocked(_ context: String, cutoff: Int, candidates: Set<String>? = nil) -> [(term: String, score: Double)] {
        guard learningEnabled, !excluded(context) else { return [] }
        var suffix = Self.trailingHan(context)
        var matches: [(String, Double)] = []
        var seen = Set<String>()
        while !suffix.isEmpty {
            if !isBlockedLocked(code: "", text: suffix, cutoff: cutoff),
               let scores = Self.combined(contextBigrams[suffix], localBigrams[suffix]) {
                for (term, score) in scores.sorted(by: Self.higherScore)
                    where score >= 0.8 && (candidates?.contains(term) ?? true)
                        && !excluded(term) && !isBlockedLocked(code: "", text: term, cutoff: cutoff)
                        && seen.insert(term).inserted {
                    matches.append((term, score))
                }
            }
            if candidates != nil && !matches.isEmpty { break }
            suffix.removeFirst()
        }
        return matches
    }

    public func topNextTerms(after prevText: String, limit: Int = 8) -> [String] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return contextMatchesLocked(prevText, cutoff: Self.cutoff)
            .prefix(limit).map(\.term)
    }

    public func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff)
    }

    public func rerank(
        candidates: [LocalCandidate], code: String, prevText: String,
        allowLearning: Bool = true, fullConsumeCount: Int? = nil
    ) -> [LocalCandidate] {
        let cleanCode = Self.compactCode(code)
        lock.lock()
        let cutoff = Self.cutoff
        let allowed = allowLearning && learningEnabled && !excluded(cleanCode) && !excluded(prevText)
        let uMap = allowed ? learnedIndex.matches(for: cleanCode) : [:]
        let visible = candidates.filter { !isBlockedLocked(code: cleanCode, text: $0.text, cutoff: cutoff) }
        let hasContext = allowed && !prevText.isEmpty && (!contextBigrams.isEmpty || !localBigrams.isEmpty)
        let matches = hasContext ? contextMatchesLocked(prevText, cutoff: cutoff, candidates: Set(visible.map(\.text))) : []
        let bMap = Dictionary(uniqueKeysWithValues: matches.map { ($0.term, $0.score) })
        lock.unlock()

        let scored: [(idx: Int, item: LocalCandidate, score: Double)] = visible.enumerated().map { idx, item in
            let uBoost = uMap[item.text] ?? 0.0
            let bBoost = bMap[item.text] ?? 0.0
            let effectiveU: Double = uBoost >= 1.2 ? min(18.0, uBoost * 1.8 + 2.0) : (uBoost >= 0.4 ? uBoost * 1.0 : 0.0)
            let effectiveB: Double = bBoost >= 0.8 ? min(10.0, bBoost * 1.4) : 0.0
            let personalBonus = item.isPersonal ? 4.0 : 0.0
            return (idx, item, item.baseScore + effectiveU + effectiveB + personalBonus)
        }

        var ranked = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.idx < rhs.idx
        }.map(\.item)
        guard !bMap.isEmpty else { return ranked }

        // Only permute existing full personal phrase slots. A pairwise exception
        // in the main comparator would break transitivity around static results.
        let fullLength = fullConsumeCount ?? cleanCode.count
        let slots = ranked.indices.filter { index in
            let item = ranked[index]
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

    private static var cutoff: Int { Int(Date().timeIntervalSince1970) - tombstoneLifetime }

    public static func compactCode(_ code: String) -> String {
        code.lowercased().filter { $0 >= "a" && $0 <= "z" }
    }

    public static func extractInitials(pinyin: String, term: String) -> String? {
        PersonalPinyinIndex.initials(code: pinyin, text: term)
    }

    private static func combined(_ remote: [String: Double]?, _ local: [String: Double]?) -> [String: Double]? {
        guard let local, let remote else { return local ?? remote }
        return remote.merging(local, uniquingKeysWith: max)
    }

    private static func reconcile(_ local: inout Scores, with remote: Scores) {
        for (key, scores) in local {
            let remaining = scores.filter { (remote[key]?[$0.key] ?? 0) + 0.001 < $0.value }
            local[key] = remaining.isEmpty ? nil : remaining
        }
    }

    private func isBlockedLocked(code: String, text: String, cutoff: Int) -> Bool {
        if (localTombstones[text] ?? 0) > cutoff || (syncedTombstones[text] ?? 0) > cutoff {
            return true
        }
        return !code.isEmpty && (syncedTombstones["\(code)\t\(text)"] ?? 0) > cutoff
    }

    private func pruneTombstonesLocked() {
        let cutoff = Self.cutoff
        syncedTombstones = syncedTombstones.filter { $0.value > cutoff }
        localTombstones = localTombstones.filter { $0.value > cutoff }
    }

    private func removeBlockedBoostsLocked() {
        removeBlockedBoostsLocked(&unigramBoost, &contextBigrams)
        removeBlockedBoostsLocked(&localUnigrams, &localBigrams)
    }

    private func removeBlockedBoostsLocked(_ u: inout Scores, _ b: inout Scores) {
        let cutoff = Self.cutoff
        for (code, boosts) in u {
            let remaining = boosts.filter { !isBlockedLocked(code: Self.compactCode(code), text: $0.key, cutoff: cutoff) }
            u[code] = remaining.isEmpty ? nil : remaining
        }
        for (prev, boosts) in b {
            let remaining = boosts.filter { !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff) }
            b[prev] = remaining.isEmpty || isBlockedLocked(code: "", text: prev, cutoff: cutoff) ? nil : remaining
        }
    }

    private func rebuildPersonalIndexLocked(_ entries: [SyncedLexiconEntry]) {
        let cutoff = Self.cutoff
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
            for source in [unigramBoost, localUnigrams] {
                for (code, terms) in source where !excluded(Self.compactCode(code)) {
                    for (term, score) in terms where !excluded(term) {
                        learned[code, default: [:]][term] = max(learned[code]?[term] ?? 0, score)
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
        syncedTombstones = [:]
        localTombstones = [:]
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
        self.bundleVersion = payload.version
        self.unigramBoost = payload.unigramBoost
        self.contextBigrams = payload.contextBigrams
        self.syncedTombstones = payload.syncedTombstones ?? [:]
        self.localTombstones = payload.localTombstones ?? [:]
        self.localUnigrams = payload.localUnigrams ?? [:]
        self.localBigrams = payload.localBigrams ?? [:]
        removeBlockedBoostsLocked()
        rebuildPersonalIndexLocked(payload.personalEntries ?? [])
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
            personalEntries: personalEntriesList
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
