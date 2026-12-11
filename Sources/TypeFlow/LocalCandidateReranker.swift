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
        var pendingDeletes: [String: Int]?
    }

    private let lock = NSLock()
    private var unigramBoost: [String: [String: Double]] = [:]
    private var contextBigrams: [String: [String: Double]] = [:]
    private var bundleVersion: Int = 0
    private var syncedTombstones: [String: Int] = [:]
    private var localTombstones: [String: Int] = [:]
    private var pendingDeletes: [String: Int] = [:]
    private let cacheURL: URL
    private static let tombstoneLifetime = 90 * 86400

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("TypeFlow", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheURL = dir.appendingPathComponent("learning_cache.json")
        loadCache()
    }

    init(cacheURL: URL) {
        self.cacheURL = cacheURL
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
        legacyDeletedIDs: [String]? = nil
    ) {
        var parsedU: [String: [String: Double]] = [:]
        for (code, entries) in rawUnigrams {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let text = pair[0] as? String, let score = pair[1] as? Double {
                    map[text] = score
                }
            }
            if !map.isEmpty { parsedU[code] = map }
        }

        var parsedB: [String: [String: Double]] = [:]
        for (prev, entries) in rawBigrams {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let next = pair[0] as? String, let score = pair[1] as? Double {
                    map[next] = score
                }
            }
            if !map.isEmpty { parsedB[prev] = map }
        }

        lock.lock()
        self.bundleVersion = version
        self.unigramBoost = parsedU
        self.contextBigrams = parsedB
        if let tombstones {
            syncedTombstones = tombstones
        } else if let legacyDeletedIDs {
            // Legacy bundles omit deletion dates. Preserve first observation across refreshes.
            let now = Int(Date().timeIntervalSince1970)
            syncedTombstones = legacyDeletedIDs.reduce(into: [:]) { entries, id in
                entries[id] = syncedTombstones[id] ?? now
            }
        }
        pruneTombstonesLocked()
        removeBlockedBoostsLocked()
        saveCacheLocked()
        lock.unlock()
    }

    /// Immediate local update after a non-sensitive commit so the user feels adaptation right away.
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
            let delta = rank > 1 ? 1.5 : 0.4
            var map = unigramBoost[cleanCode] ?? [:]
            map[cleanText] = min(30.0, (map[cleanText] ?? 0.0) + delta)
            unigramBoost[cleanCode] = map
        }
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && cleanText.count <= 6
            && !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff) {
            var bmap = contextBigrams[cleanPrev] ?? [:]
            bmap[cleanText] = min(30.0, (bmap[cleanText] ?? 0.0) + 1.0)
            contextBigrams[cleanPrev] = bmap
        }
        saveCacheLocked()
    }

    func blockLocalTerm(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        pruneTombstonesLocked()
        let timestamp = Int(Date().timeIntervalSince1970)
        localTombstones[text] = timestamp
        pendingDeletes[text] = timestamp
        removeBlockedBoostsLocked()
        saveCacheLocked()
    }

    func pendingTermDeletions() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return pendingDeletes.filter { $0.value > Self.cutoff }
    }

    func acknowledgeDeletions(_ sent: [String: Int]) {
        lock.lock()
        defer { lock.unlock() }
        for (text, timestamp) in sent where pendingDeletes[text] == timestamp {
            pendingDeletes.removeValue(forKey: text)
        }
        pruneTombstonesLocked()
        saveCacheLocked()
    }

    func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff)
    }

    private static var cutoff: Int { Int(Date().timeIntervalSince1970) - tombstoneLifetime }

    private static func compactCode(_ code: String) -> String {
        code.lowercased().filter { $0 >= "a" && $0 <= "z" }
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
        pendingDeletes = pendingDeletes.filter { $0.value > cutoff }
    }

    private func removeBlockedBoostsLocked() {
        let cutoff = Self.cutoff
        for (code, boosts) in unigramBoost {
            let remaining = boosts.filter { !isBlockedLocked(code: code, text: $0.key, cutoff: cutoff) }
            unigramBoost[code] = remaining.isEmpty ? nil : remaining
        }
        for (prev, boosts) in contextBigrams {
            let remaining = boosts.filter { !isBlockedLocked(code: "", text: $0.key, cutoff: cutoff) }
            contextBigrams[prev] = remaining.isEmpty || isBlockedLocked(code: "", text: prev, cutoff: cutoff) ? nil : remaining
        }
    }

    /// Reranks current page candidates in-memory and returns both reordered items and
    /// `indexMap[displayIndex] == originalRimeIndex`.
    public func rerank(
        candidates: [RimeCandidateItem],
        code: String,
        prevText: String
    ) -> (items: [RimeCandidateItem], indexMap: [Int]) {
        let cleanCode = Self.compactCode(code)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        let uMap = cleanCode.isEmpty ? nil : unigramBoost[cleanCode]
        let bMap = cleanPrev.isEmpty ? nil : contextBigrams[cleanPrev]
        let cutoff = Self.cutoff
        let visible = candidates.enumerated().filter {
            !isBlockedLocked(code: cleanCode, text: $0.element.text, cutoff: cutoff)
        }
        lock.unlock()

        let initials = cleanCode.count >= 2 && cleanCode.allSatisfy { "bcdfghjklmnpqrstvwxyz".contains($0) }
        if uMap == nil && bMap == nil && !initials {
            return (visible.map(\.element), visible.map(\.offset))
        }

        let scored: [(origIdx: Int, item: RimeCandidateItem, score: Double)] = visible.map { idx, item in
            let base = Double(candidates.count - idx)
            let uBoost = (uMap?[item.text] ?? 0.0)
            let bBoost = (bMap?[item.text] ?? 0.0)
            // Require meaningful learned signal before overtaking base Rime rank
            let effectiveU = uBoost >= 2.0 ? min(6.0, uBoost * 0.45) : 0.0
            let effectiveB = bBoost >= 1.5 ? min(6.0, bBoost * 0.55) : 0.0
            return (idx, item, base + effectiveU + effectiveB + (initials && item.text.count == cleanCode.count ? 2.5 : 0))
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.origIdx < rhs.origIdx
        }

        return (sorted.map(\.item), sorted.map(\.origIdx))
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
        self.pendingDeletes = payload.pendingDeletes ?? [:]
    }

    private func saveCacheLocked() {
        let payload = CachePayload(
            version: bundleVersion,
            unigramBoost: unigramBoost,
            contextBigrams: contextBigrams,
            syncedTombstones: syncedTombstones,
            localTombstones: localTombstones,
            pendingDeletes: pendingDeletes
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
