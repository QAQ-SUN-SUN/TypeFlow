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
    }

    private let lock = NSLock()
    private var unigramBoost: [String: [String: Double]] = [:]
    private var contextBigrams: [String: [String: Double]] = [:]
    private var bundleVersion: Int = 0
    private var syncedTombstones: [String: Int] = [:]
    private var localTombstones: [String: Int] = [:]
    private typealias Scores = [String: [String: Double]]
    private var localUnigrams: Scores = [:]
    private var localBigrams: Scores = [:]
    private var cacheURL: URL
    private static let tombstoneLifetime = 90 * 86400

    private init() {
        let fm = FileManager.default
        let dir = AppEnvironment.dataDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheURL = dir.appendingPathComponent("learning-\(ConfigStore.shared.config.learningScope).json")
        loadCache()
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
        legacyDeletedIDs: [String]? = nil
    ) {
        var parsedU: [String: [String: Double]] = [:]
        for (code, entries) in rawUnigrams {
            let cleanCode = Self.compactCode(code)
            guard !cleanCode.isEmpty else { continue }
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let text = pair[0] as? String, let score = Self.parseScore(pair[1]) {
                    map[text] = score
                }
            }
            if !map.isEmpty { parsedU[cleanCode] = map }
        }

        var parsedB: [String: [String: Double]] = [:]
        for (prev, entries) in rawBigrams {
            var map: [String: Double] = [:]
            for pair in entries where pair.count >= 2 {
                if let next = pair[0] as? String, let score = Self.parseScore(pair[1]) {
                    map[next] = score
                }
            }
            if !map.isEmpty { parsedB[prev] = map }
        }

        lock.lock()
        guard version >= bundleVersion else { lock.unlock(); return }
        self.bundleVersion = version
        // Acknowledging a POST does not imply the next top-eight snapshot contains the
        // preference. Retire a local score only once the downloaded score covers it.
        Self.reconcile(&localUnigrams, with: parsedU)
        Self.reconcile(&localBigrams, with: parsedB)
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
        // A local block remains authoritative until it is visible on the host. Then
        // a later host unblock must be able to clear it on this device as well.
        localTombstones = localTombstones.filter { (syncedTombstones[$0.key] ?? 0) < $0.value }
        pruneTombstonesLocked()
        removeBlockedBoostsLocked()
        saveCacheLocked()
        lock.unlock()
    }

    private static func reconcile(_ local: inout Scores, with remote: Scores) {
        for (key, scores) in local {
            let remaining = scores.filter { (remote[key]?[$0.key] ?? 0) + 0.001 < $0.value }
            local[key] = remaining.isEmpty ? nil : remaining
        }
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
            let delta = rank > 1 ? 1.5 : 0.5
            let base = max(unigramBoost[cleanCode]?[cleanText] ?? 0, localUnigrams[cleanCode]?[cleanText] ?? 0)
            localUnigrams[cleanCode, default: [:]][cleanText] = min(30, base + delta)
        }
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && cleanText.count <= 6
            && !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff) {
            let base = max(contextBigrams[cleanPrev]?[cleanText] ?? 0, localBigrams[cleanPrev]?[cleanText] ?? 0)
            localBigrams[cleanPrev, default: [:]][cleanText] = min(30, base + 1)
        }
        saveCacheLocked()
    }

    func blockLocalTerm(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        pruneTombstonesLocked()
        let timestamp = Int(Date().timeIntervalSince1970)
        localTombstones[text] = timestamp
        removeBlockedBoostsLocked()
        saveCacheLocked()
    }

    func isBlocked(code: String = "", text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isBlockedLocked(code: Self.compactCode(code), text: text, cutoff: Self.cutoff)
    }

    private static var cutoff: Int { Int(Date().timeIntervalSince1970) - tombstoneLifetime }

    private static func parseScore(_ raw: Any) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let value = num.doubleValue
        return value.isFinite ? value : nil
    }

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
    }

    private func removeBlockedBoostsLocked() {
        removeBlockedBoostsLocked(&unigramBoost, &contextBigrams)
        removeBlockedBoostsLocked(&localUnigrams, &localBigrams)
    }

    private func removeBlockedBoostsLocked(_ unigramBoost: inout Scores, _ contextBigrams: inout Scores) {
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
        prevText: String,
        sceneBoost: ((String) -> Double)? = nil
    ) -> (items: [RimeCandidateItem], indexMap: [Int]) {
        let cleanCode = Self.compactCode(code)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        let uMap = Self.combined(unigramBoost[cleanCode], localUnigrams[cleanCode])
        let bMap = Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev])
        let cutoff = Self.cutoff
        let visible = candidates.enumerated().filter {
            !isBlockedLocked(code: cleanCode, text: $0.element.text, cutoff: cutoff)
        }
        lock.unlock()

        let initials = cleanCode.count >= 2 && cleanCode.allSatisfy { "bcdfghjklmnpqrstvwxyz".contains($0) }
        if uMap == nil && bMap == nil && !initials && sceneBoost == nil {
            return (visible.map(\.element), visible.map(\.offset))
        }

        let scored: [(origIdx: Int, item: RimeCandidateItem, score: Double)] = visible.map { idx, item in
            let base = Double(candidates.count - idx)
            let uBoost = (uMap?[item.text] ?? 0.0)
            let bBoost = (bMap?[item.text] ?? 0.0)
            // Stronger gradient boost curve so synced habits from other devices reliably take effect on page 1
            let effectiveU: Double = uBoost >= 1.2 ? min(12.0, uBoost * 1.45 + 0.8) : (uBoost >= 0.4 ? uBoost * 0.8 : 0.0)
            let effectiveB: Double = bBoost >= 0.8 ? min(8.0, bBoost * 1.2) : 0.0
            let scene = sceneBoost?(item.text) ?? 0
            return (idx, item, base + effectiveU + effectiveB + scene + (initials && item.text.count == cleanCode.count ? 2.5 : 0))
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.origIdx < rhs.origIdx
        }

        return (sorted.map(\.item), sorted.map(\.origIdx))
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
        localUnigrams = payload.localUnigrams ?? [:]
        localBigrams = payload.localBigrams ?? [:]
    }

    private func saveCacheLocked() {
        let payload = CachePayload(
            version: bundleVersion,
            unigramBoost: unigramBoost,
            contextBigrams: contextBigrams,
            syncedTombstones: syncedTombstones,
            localTombstones: localTombstones,
            localUnigrams: localUnigrams,
            localBigrams: localBigrams
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
