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
    private var index = PersonalPinyinIndex()
    private var exclusions: [String] = []
    private var cacheURL: URL
    private static let tombstoneLifetime = 90 * 86400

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
        legacyDeletedIDs: [String]? = nil
    ) {
        var parsedU: [String: [String: Double]] = [:]
        for (code, entries) in rawUnigrams {
            let cleanCode = Self.compactCode(code)
            guard !cleanCode.isEmpty else { continue }
            var map = parsedU[cleanCode] ?? [:]
            for pair in entries where pair.count >= 2 {
                if let text = pair[0] as? String, let score = Self.parseScore(pair[1]) {
                    map[text] = max(map[text] ?? score, score)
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
        rebuildIndexLocked()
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
        guard !excluded(cleanCode), !excluded(cleanText), !excluded(cleanPrev),
              !isBlockedLocked(code: cleanCode, text: cleanText, cutoff: cutoff) else { return }
        if !cleanCode.isEmpty {
            let delta = rank > 1 ? 1.5 : 0.5
            let base = max(unigramBoost[cleanCode]?[cleanText] ?? 0, localUnigrams[cleanCode]?[cleanText] ?? 0)
            let updated = min(30, base + delta)
            localUnigrams[cleanCode, default: [:]][cleanText] = updated
            index.record(code: cleanCode, text: cleanText, score: updated)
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
        rebuildIndexLocked()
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
        personalized: Bool = true,
        recallLimit: Int = 0,
        permitsTerm: (String) -> Bool = { _ in true },
        sceneBoost: ((String) -> Double)? = nil
    ) -> (items: [RimeCandidateItem], indexMap: [Int]) {
        let cleanCode = Self.compactCode(code)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        let cutoff = Self.cutoff
        let usePersonal = personalized && !excluded(cleanCode) && !excluded(cleanPrev)
        let unigrams = usePersonal ? index.matches(for: cleanCode).filter {
            !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff)
        } : [:]
        let bMap = usePersonal ? Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev]) : nil
        var visible = candidates.enumerated().filter {
            !isBlockedLocked(code: cleanCode, text: $0.element.text, cutoff: cutoff)
        }
        lock.unlock()

        let uMap = unigrams.filter { permitsTerm($0.key) }
        let suggested = cleanCode.count >= 2
            ? Self.suggestions(uMap.filter { $0.key.count >= 2 }, context: bMap, limit: recallLimit)
            : []
        for term in suggested where !visible.contains(where: { $0.element.text == term }) {
            visible.append((-2, RimeCandidateItem(id: -2, text: term, comment: "")))
        }

        let initials = cleanCode.count >= 2 && cleanCode.allSatisfy { "bcdfghjklmnpqrstvwxyz".contains($0) }
        if uMap.isEmpty && bMap == nil && !initials && sceneBoost == nil {
            return (visible.map(\.element), visible.map(\.offset))
        }

        let scored: [(origIdx: Int, item: RimeCandidateItem, score: Double, context: Double)] = visible.map { idx, item in
            // Give recalled and already visible personal suggestions the same
            // starting position. Keep each native item's true selection index.
            let base = Double(candidates.count - (suggested.contains(item.text) ? 0 : idx))
            let uBoost = uMap[item.text] ?? 0
            let allowed = usePersonal && (uMap[item.text] != nil ||
                ((bMap?[item.text] != nil || sceneBoost != nil) && permitsTerm(item.text)))
            let bBoost = allowed ? bMap?[item.text] ?? 0 : 0
            // Stronger gradient boost curve so synced habits from other devices reliably take effect on page 1
            let effectiveU: Double = uBoost >= 1.2 ? min(12.0, uBoost * 1.45 + 0.8) : (uBoost >= 0.4 ? uBoost * 0.8 : 0.0)
            let effectiveB: Double = bBoost >= 0.8 ? min(8.0, bBoost * 1.2) : 0.0
            let scene = allowed ? sceneBoost?(item.text) ?? 0 : 0
            let score = base + effectiveU + effectiveB + scene + (initials && item.text.count == cleanCode.count ? 2.5 : 0)
            return (idx, item, score, suggested.contains(item.text) && bBoost >= 0.8 ? bBoost : 0)
        }

        let sorted = scored.sorted { lhs, rhs in
            if lhs.context != rhs.context { return lhs.context > rhs.context }
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            if lhs.origIdx == -2 || rhs.origIdx == -2 {
                return lhs.origIdx != -2
            }
            return lhs.origIdx < rhs.origIdx
        }

        return (sorted.map(\.item), sorted.map(\.origIdx))
    }

    public func suggestedPersonalTerms(forCode code: String, prevText: String = "", limit: Int = 2) -> [String] {
        guard limit > 0 else { return [] }
        let cleanCode = Self.compactCode(code)
        let previous = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let cutoff = Self.cutoff
        guard !excluded(cleanCode), !excluded(previous) else {
            lock.unlock()
            return []
        }
        let merged = index.matches(for: cleanCode).filter {
            !isBlockedLocked(code: cleanCode, text: $0.key, cutoff: cutoff)
        }
        let context = Self.combined(contextBigrams[previous], localBigrams[previous])
        lock.unlock()
        return Self.suggestions(merged, context: context, limit: limit)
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

    public func topNextTerms(after prevText: String, limit: Int = 5) -> [String] {
        guard limit > 0 else { return [] }
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty else { return [] }

        lock.lock()
        let cutoff = Self.cutoff
        guard !excluded(cleanPrev), !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff),
              let merged = Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev]),
              !merged.isEmpty else {
            lock.unlock()
            return []
        }
        let filtered = merged.filter { text, score in
            score >= 0.8 && !excluded(text) && !isBlockedLocked(code: "", text: text, cutoff: cutoff)
        }
        lock.unlock()

        return filtered
            .sorted { lhs, rhs in
                if abs(lhs.value - rhs.value) > 0.001 {
                    return lhs.value > rhs.value
                }
                return lhs.key < rhs.key
            }
            .prefix(limit)
            .map(\.key)
    }

    private func rebuildIndexLocked() {
        var scores = unigramBoost
        for (code, words) in localUnigrams {
            scores[code, default: [:]].merge(words, uniquingKeysWith: max)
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
        localUnigrams = payload.localUnigrams ?? [:]
        localBigrams = payload.localBigrams ?? [:]
        pruneTombstonesLocked()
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
            localBigrams: localBigrams
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
