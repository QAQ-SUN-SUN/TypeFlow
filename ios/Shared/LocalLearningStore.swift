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
    private var personalEntriesByCompactPinyin: [String: [SyncedLexiconEntry]] = [:]
    private var personalEntriesList: [SyncedLexiconEntry] = []
    private var cacheURL: URL
    private var lastLoadedModDate: Date?
    private static let tombstoneLifetime = 90 * 86400

    private init() {
        let dir = ConfigStore.shared.sharedDataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheURL = dir.appendingPathComponent("learning-\(ConfigStore.shared.config.learningScope).json")
        loadCacheLocked()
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
        let cutoff = Self.cutoff
        let filtered = entries.filter { !isBlockedLocked(code: Self.compactCode($0.pinyin), text: $0.term, cutoff: cutoff) }
        rebuildPersonalIndexLocked(filtered)
        saveCacheLocked()
    }

    public func personalTerms(forCompactCode code: String) -> [(term: String, weight: Int)] {
        let compact = Self.compactCode(code)
        guard !compact.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff
        var results: [(String, Int)] = []
        var seen = Set<String>()
        if let direct = personalEntriesByCompactPinyin[compact] {
            for entry in direct where !isBlockedLocked(code: compact, text: entry.term, cutoff: cutoff) {
                if seen.insert(entry.term).inserted {
                    results.append((entry.term, entry.weight))
                }
            }
        }
        // Also surface learned unigram terms that aren't in the static dict yet
        if let uMap = Self.combined(unigramBoost[compact], localUnigrams[compact]) {
            for (term, score) in uMap.sorted(by: { $0.value > $1.value }) where score >= 0.4 {
                if !isBlockedLocked(code: compact, text: term, cutoff: cutoff), seen.insert(term).inserted {
                    results.append((term, Int(score * 100)))
                }
            }
        }
        return results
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
        rebuildPersonalIndexLocked(personalEntriesList.filter {
            !isBlockedLocked(code: Self.compactCode($0.pinyin), text: $0.term, cutoff: Self.cutoff)
        })
        saveCacheLocked()
    }

    public func recordLocalCommit(code: String, text: String, rank: Int, prevText: String) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff
        guard !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }
        if !cleanCode.isEmpty {
            let delta = rank > 1 ? 1.5 : 0.5
            let base = max(unigramBoost[cleanCode]?[cleanText] ?? 0, localUnigrams[cleanCode]?[cleanText] ?? 0)
            localUnigrams[cleanCode, default: [:]][cleanText] = min(30, base + delta)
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
        rebuildPersonalIndexLocked(personalEntriesList.filter {
            !isBlockedLocked(code: Self.compactCode($0.pinyin), text: $0.term, cutoff: Self.cutoff)
        })
        saveCacheLocked()
    }

    public func topNextTerms(after prevText: String, limit: Int = 8) -> [String] {
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty, limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let cutoff = Self.cutoff
        guard !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff),
              let bMap = Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev]) else {
            return []
        }
        return bMap
            .filter { $0.value >= 1.0 && !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff) }
            .sorted { lhs, rhs in
                if abs(lhs.value - rhs.value) > 0.001 { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(limit)
            .map(\.key)
    }

    public func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff)
    }

    public func rerank(candidates: [LocalCandidate], code: String, prevText: String) -> [LocalCandidate] {
        let cleanCode = Self.compactCode(code)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        let uMap = Self.combined(unigramBoost[cleanCode], localUnigrams[cleanCode])
        let bMap = Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev])
        let cutoff = Self.cutoff
        let visible = candidates.filter { !isBlockedLocked(code: cleanCode, text: $0.text, cutoff: cutoff) }
        lock.unlock()

        let scored: [(idx: Int, item: LocalCandidate, score: Double)] = visible.enumerated().map { idx, item in
            let uBoost = uMap?[item.text] ?? 0.0
            let bBoost = bMap?[item.text] ?? 0.0
            let effectiveU: Double = uBoost >= 1.2 ? min(18.0, uBoost * 1.8 + 2.0) : (uBoost >= 0.4 ? uBoost * 1.0 : 0.0)
            let effectiveB: Double = bBoost >= 0.8 ? min(10.0, bBoost * 1.4) : 0.0
            let personalBonus = item.isPersonal ? 4.0 : 0.0
            return (idx, item, item.baseScore + effectiveU + effectiveB + personalBonus)
        }

        return scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            return lhs.idx < rhs.idx
        }.map(\.item)
    }

    private static var cutoff: Int { Int(Date().timeIntervalSince1970) - tombstoneLifetime }

    public static func compactCode(_ code: String) -> String {
        code.lowercased().filter { $0 >= "a" && $0 <= "z" }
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
            let remaining = boosts.filter { !isBlockedLocked(code: code, text: $0.key, cutoff: cutoff) }
            u[code] = remaining.isEmpty ? nil : remaining
        }
        for (prev, boosts) in b {
            let remaining = boosts.filter { !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff) }
            b[prev] = remaining.isEmpty || isBlockedLocked(code: "", text: prev, cutoff: cutoff) ? nil : remaining
        }
    }

    private func rebuildPersonalIndexLocked(_ entries: [SyncedLexiconEntry]) {
        personalEntriesList = entries
        var map: [String: [SyncedLexiconEntry]] = [:]
        for entry in entries {
            let compact = Self.compactCode(entry.pinyin)
            guard !compact.isEmpty else { continue }
            map[compact, default: []].append(entry)
        }
        for (k, list) in map {
            map[k] = list.sorted { $0.weight > $1.weight }
        }
        personalEntriesByCompactPinyin = map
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
        personalEntriesByCompactPinyin = [:]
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
