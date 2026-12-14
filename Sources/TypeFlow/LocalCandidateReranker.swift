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
    private var initialsBoost: Scores = [:]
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
        initialsBoost = [:]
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
        rebuildInitialsBoostLocked()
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
            let updated = min(30, base + delta)
            localUnigrams[cleanCode, default: [:]][cleanText] = updated
            if let initials = Self.extractInitials(code: code, text: cleanText),
               !isBlockedLocked(code: initials, text: cleanText, cutoff: cutoff) {
                let existing = initialsBoost[initials]?[cleanText] ?? 0
                if updated > existing {
                    initialsBoost[initials, default: [:]][cleanText] = updated
                }
            }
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
        rebuildInitialsBoostLocked()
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
        let exactU = Self.combined(unigramBoost[cleanCode], localUnigrams[cleanCode])
        let uMap = Self.combined(exactU, initialsBoost[cleanCode])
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

    public func suggestedPersonalTerms(forCode code: String, limit: Int = 2) -> [String] {
        guard limit > 0 else { return [] }
        let cleanCode = Self.compactCode(code)
        guard !cleanCode.isEmpty else { return [] }

        lock.lock()
        let exactU = Self.combined(unigramBoost[cleanCode], localUnigrams[cleanCode])
        let merged = Self.combined(exactU, initialsBoost[cleanCode])
        let cutoff = Self.cutoff
        guard let merged, !merged.isEmpty else {
            lock.unlock()
            return []
        }
        let filtered = merged.filter { text, score in
            score >= 0.4 && !isBlockedLocked(code: cleanCode, text: text, cutoff: cutoff)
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

    public func topNextTerms(after prevText: String, limit: Int = 5) -> [String] {
        guard limit > 0 else { return [] }
        let cleanPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrev.isEmpty else { return [] }

        lock.lock()
        let cutoff = Self.cutoff
        guard !isBlockedLocked(code: "", text: cleanPrev, cutoff: cutoff),
              let merged = Self.combined(contextBigrams[cleanPrev], localBigrams[cleanPrev]),
              !merged.isEmpty else {
            lock.unlock()
            return []
        }
        let filtered = merged.filter { text, score in
            score >= 1.0 && !isBlockedLocked(code: "", text: text, cutoff: cutoff)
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

    private func rebuildInitialsBoostLocked() {
        var rebuilt: Scores = [:]
        let cutoff = Self.cutoff
        func ingest(_ source: Scores) {
            for (code, entries) in source {
                for (text, score) in entries {
                    guard !isBlockedLocked(code: code, text: text, cutoff: cutoff),
                          let initials = Self.extractInitials(code: code, text: text),
                          !isBlockedLocked(code: initials, text: text, cutoff: cutoff) else {
                        continue
                    }
                    let existing = rebuilt[initials]?[text] ?? 0
                    if score > existing {
                        rebuilt[initials, default: [:]][text] = score
                    }
                }
            }
        }
        ingest(unigramBoost)
        ingest(localUnigrams)
        initialsBoost = rebuilt
    }

    private static let validSyllables: Set<String> = [
        // Zero-initial
        "a", "o", "e", "ai", "ei", "ao", "ou", "an", "en", "ang", "eng", "er",
        "yi", "ya", "yo", "ye", "yao", "you", "yan", "yin", "yang", "ying", "yong",
        "wu", "wa", "wo", "wai", "wei", "wan", "wen", "wang", "weng",
        "yu", "yue", "yuan", "yun",
        // b
        "ba", "bo", "bai", "bei", "bao", "ban", "ben", "bang", "beng",
        "bi", "bie", "biao", "bian", "bin", "bing", "bu",
        // p
        "pa", "po", "pai", "pei", "pao", "pou", "pan", "pen", "pang", "peng",
        "pi", "pie", "piao", "pian", "pin", "ping", "pu",
        // m
        "ma", "mo", "me", "mai", "mei", "mao", "mou", "man", "men", "mang", "meng",
        "mi", "mie", "miao", "miu", "mian", "min", "ming", "mu",
        // f
        "fa", "fo", "fei", "fou", "fan", "fen", "fang", "feng", "fu",
        // d
        "da", "de", "dai", "dei", "dao", "dou", "dan", "den", "dang", "deng",
        "di", "dia", "die", "diao", "diu", "dian", "ding", "dong",
        "du", "duo", "dui", "duan", "dun",
        // t
        "ta", "te", "tai", "tei", "tao", "tou", "tan", "tang", "teng",
        "ti", "tie", "tiao", "tian", "ting", "tong",
        "tu", "tuo", "tui", "tuan", "tun",
        // n
        "na", "ne", "nai", "nei", "nao", "nou", "nan", "nen", "nang", "neng",
        "ni", "nie", "niao", "niu", "nian", "nin", "niang", "ning", "nong",
        "nu", "nuo", "nuan", "nv", "nve",
        // l
        "la", "lo", "le", "lai", "lei", "lao", "lou", "lan", "lang", "leng",
        "li", "lia", "lie", "liao", "liu", "lian", "lin", "liang", "ling", "long",
        "lu", "luo", "luan", "lun", "lv", "lve",
        // g
        "ga", "ge", "gai", "gei", "gao", "gou", "gan", "gen", "gang", "geng", "gong",
        "gu", "gua", "guo", "guai", "gui", "guan", "gun", "guang",
        // k
        "ka", "ke", "kai", "kei", "kao", "kou", "kan", "ken", "kang", "keng", "kong",
        "ku", "kua", "kuo", "kuai", "kui", "kuan", "kun", "kuang",
        // h
        "ha", "he", "hai", "hei", "hao", "hou", "han", "hen", "hang", "heng", "hong",
        "hu", "hua", "huo", "huai", "hui", "huan", "hun", "huang",
        // j
        "ji", "jia", "jie", "jiao", "jiu", "jian", "jin", "jiang", "jing", "jiong",
        "ju", "jue", "juan", "jun",
        // q
        "qi", "qia", "qie", "qiao", "qiu", "qian", "qin", "qiang", "qing", "qiong",
        "qu", "que", "quan", "qun",
        // x
        "xi", "xia", "xie", "xiao", "xiu", "xian", "xin", "xiang", "xing", "xiong",
        "xu", "xue", "xuan", "xun",
        // zh
        "zha", "zhe", "zhi", "zhai", "zhei", "zhao", "zhou", "zhan", "zhen", "zhang", "zheng", "zhong",
        "zhu", "zhua", "zhuo", "zhuai", "zhui", "zhuan", "zhun", "zhuang",
        // ch
        "cha", "che", "chi", "chai", "chao", "chou", "chan", "chen", "chang", "cheng", "chong",
        "chu", "chua", "chuo", "chuai", "chui", "chuan", "chun", "chuang",
        // sh
        "sha", "she", "shi", "shai", "shei", "shao", "shou", "shan", "shen", "shang", "sheng",
        "shu", "shua", "shuo", "shuai", "shui", "shuan", "shun", "shuang",
        // r
        "re", "ri", "rao", "rou", "ran", "ren", "rang", "reng", "rong",
        "ru", "rua", "ruo", "rui", "ruan", "run",
        // z
        "za", "ze", "zi", "zai", "zei", "zao", "zou", "zan", "zen", "zang", "zeng", "zong",
        "zu", "zuo", "zui", "zuan", "zun",
        // c
        "ca", "ce", "ci", "cai", "cao", "cou", "can", "cen", "cang", "ceng", "cong",
        "cu", "cuo", "cui", "cuan", "cun",
        // s
        "sa", "se", "si", "sai", "sao", "sou", "san", "sen", "sang", "seng", "song",
        "su", "suo", "sui", "suan", "sun"
    ]

    private static func isHanWord(_ text: String) -> Bool {
        let count = text.unicodeScalars.count
        guard (2...6).contains(count) else { return false }
        return text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func segmentSyllables(_ lowerWord: String) -> [String]? {
        let chars = Array(lowerWord)
        let n = chars.count
        guard n > 0 else { return nil }

        var bestCount = Array(repeating: Int.max, count: n + 1)
        var bestPenalty = Array(repeating: Int.max, count: n + 1)
        var prevIndex = Array(repeating: -1, count: n + 1)
        bestCount[0] = 0
        bestPenalty[0] = 0

        for i in 0..<n {
            guard bestCount[i] != Int.max else { continue }
            let maxLen = min(6, n - i)
            for len in 1...maxLen {
                let candidate = String(chars[i..<(i + len)])
                guard validSyllables.contains(candidate) else { continue }
                let newCount = bestCount[i] + 1
                let newPenalty = bestPenalty[i] + (len == 1 ? 1 : 0)
                let next = i + len
                if newCount < bestCount[next] || (newCount == bestCount[next] && newPenalty < bestPenalty[next]) {
                    bestCount[next] = newCount
                    bestPenalty[next] = newPenalty
                    prevIndex[next] = i
                }
            }
        }

        guard bestCount[n] != Int.max else { return nil }
        var syllables: [String] = []
        syllables.reserveCapacity(bestCount[n])
        var cursor = n
        while cursor > 0 {
            let start = prevIndex[cursor]
            syllables.append(String(chars[start..<cursor]))
            cursor = start
        }
        syllables.reverse()
        return syllables
    }

    public static func extractInitials(code: String, text: String) -> String? {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isHanWord(cleanText) else { return nil }
        let charCount = cleanText.unicodeScalars.count

        let lowered = code.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lowered.isEmpty else { return nil }

        let compact = compactCode(lowered)
        guard compact.count > charCount else { return nil }

        if lowered.contains(" ") || lowered.contains("'") {
            let parts = lowered.split { $0 == " " || $0 == "'" }.map { part in
                part.filter { $0 >= "a" && $0 <= "z" }
            }.filter { !$0.isEmpty }
            if parts.count == charCount {
                let initials = String(parts.compactMap(\.first))
                if initials.count == charCount && initials != compact {
                    return initials
                }
            }
        }

        if let syllables = segmentSyllables(compact), syllables.count == charCount {
            let initials = String(syllables.compactMap(\.first))
            if initials.count == charCount && initials != compact {
                return initials
            }
        }
        return nil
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
        rebuildInitialsBoostLocked()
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
