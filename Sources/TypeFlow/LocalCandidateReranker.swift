import Foundation

/// Ultra-fast (<0.1ms) in-memory candidate reranker combining synced personal
/// unigram selection preferences and context bigrams, plus immediate local updates.
public final class LocalCandidateReranker {
    public static let shared = LocalCandidateReranker()

    private struct CachePayload: Codable {
        var version: Int
        var unigramBoost: [String: [String: Double]]
        var contextBigrams: [String: [String: Double]]
    }

    private let lock = NSLock()
    private var unigramBoost: [String: [String: Double]] = [:]
    private var contextBigrams: [String: [String: Double]] = [:]
    private var bundleVersion: Int = 0
    private let cacheURL: URL

    private init() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("TypeFlow", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheURL = dir.appendingPathComponent("learning_cache.json")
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
        contextBigrams rawBigrams: [String: [[Any]]]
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
        saveCacheLocked()
        lock.unlock()
    }

    /// Immediate local update after a non-sensitive commit so the user feels adaptation right away.
    public func recordLocalCommit(code: String, text: String, rank: Int, prevText: String) {
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "")
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }

        lock.lock()
        if !cleanCode.isEmpty {
            let delta = rank > 1 ? 1.5 : 0.4
            var map = unigramBoost[cleanCode] ?? [:]
            map[cleanText] = min(30.0, (map[cleanText] ?? 0.0) + delta)
            unigramBoost[cleanCode] = map
        }
        if !cleanPrev.isEmpty && cleanPrev.count <= 6 && cleanText.count <= 6 {
            var bmap = contextBigrams[cleanPrev] ?? [:]
            bmap[cleanText] = min(30.0, (bmap[cleanText] ?? 0.0) + 1.0)
            contextBigrams[cleanPrev] = bmap
        }
        saveCacheLocked()
        lock.unlock()
    }

    /// Reranks current page candidates in-memory and returns both reordered items and
    /// `indexMap[displayIndex] == originalRimeIndex`.
    public func rerank(
        candidates: [RimeCandidateItem],
        code: String,
        prevText: String
    ) -> (items: [RimeCandidateItem], indexMap: [Int]) {
        guard candidates.count > 1 else {
            return (candidates, Array(0..<candidates.count))
        }
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "")
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        let uMap = cleanCode.isEmpty ? nil : unigramBoost[cleanCode]
        let bMap = cleanPrev.isEmpty ? nil : contextBigrams[cleanPrev]
        lock.unlock()

        let initials = cleanCode.count >= 2 && cleanCode.allSatisfy { "bcdfghjklmnpqrstvwxyz".contains($0) }
        if uMap == nil && bMap == nil && !initials {
            return (candidates, Array(0..<candidates.count))
        }

        let scored: [(origIdx: Int, item: RimeCandidateItem, score: Double)] = candidates.enumerated().map { idx, item in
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
    }

    private func saveCacheLocked() {
        let payload = CachePayload(
            version: bundleVersion,
            unigramBoost: unigramBoost,
            contextBigrams: contextBigrams
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
