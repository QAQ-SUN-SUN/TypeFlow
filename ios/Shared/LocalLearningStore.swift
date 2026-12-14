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
    private var personalEntriesByInitials: [String: [SyncedLexiconEntry]] = [:]
    private var initialsBoost: Scores = [:]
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
        // Surface personal & learned entries via abbreviated initials (e.g. "wcq" -> "王楚淇")
        if compact.count >= 2 && compact.count <= 6 {
            if let abbrEntries = personalEntriesByInitials[compact] {
                for entry in abbrEntries {
                    let fullCode = Self.compactCode(entry.pinyin)
                    guard !isBlockedLocked(code: compact, text: entry.term, cutoff: cutoff),
                          !isBlockedLocked(code: fullCode, text: entry.term, cutoff: cutoff) else {
                        continue
                    }
                    if seen.insert(entry.term).inserted {
                        results.append((entry.term, entry.weight))
                    }
                }
            }
            if let abbrMap = initialsBoost[compact] {
                for (term, score) in abbrMap.sorted(by: { $0.value > $1.value }) where score >= 0.4 {
                    if !isBlockedLocked(code: compact, text: term, cutoff: cutoff), seen.insert(term).inserted {
                        results.append((term, Int(score * 100)))
                    }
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
        rebuildInitialsBoostLocked()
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
            let updated = min(30, base + delta)
            localUnigrams[cleanCode, default: [:]][cleanText] = updated
            if let abbr = Self.extractInitials(pinyin: cleanCode, term: cleanText),
               abbr != cleanCode,
               !isBlockedLocked(code: abbr, text: cleanText, cutoff: cutoff) {
                let prevAbbr = initialsBoost[abbr]?[cleanText] ?? 0.0
                if updated > prevAbbr {
                    initialsBoost[abbr, default: [:]][cleanText] = updated
                }
            }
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
        rebuildInitialsBoostLocked()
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
        let exactUMap = Self.combined(unigramBoost[cleanCode], localUnigrams[cleanCode])
        let uMap = Self.combined(exactUMap, initialsBoost[cleanCode])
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

    private static let mandarinSyllables: Set<String> = [
        "a", "ai", "an", "ang", "ao", "e", "ei", "en", "eng", "er", "o", "ou",
        "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng", "bi", "bian", "biao", "bie", "bin", "bing", "bo", "bu",
        "pa", "pai", "pan", "pang", "pao", "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu",
        "ma", "mai", "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian", "miao", "mie", "min", "ming", "miu", "mo", "mou", "mu",
        "fa", "fan", "fang", "fei", "fen", "feng", "fiao", "fo", "fou", "fu",
        "da", "dai", "dan", "dang", "dao", "de", "dei", "den", "deng", "di", "dia", "dian", "diao", "die", "ding", "diu", "dong", "dou", "du", "duan", "dui", "dun", "duo",
        "ta", "tai", "tan", "tang", "tao", "te", "tei", "teng", "ti", "tian", "tiao", "tie", "ting", "tong", "tou", "tu", "tuan", "tui", "tun", "tuo",
        "na", "nai", "nan", "nang", "nao", "ne", "nei", "nen", "neng", "ni", "nian", "niang", "niao", "nie", "nin", "ning", "niu", "nong", "nou", "nu", "nuan", "nue", "nun", "nuo", "nv", "nve",
        "la", "lai", "lan", "lang", "lao", "le", "lei", "leng", "li", "lia", "lian", "liang", "liao", "lie", "lin", "ling", "liu", "lo", "long", "lou", "lu", "luan", "lue", "lun", "luo", "lv", "lve",
        "ga", "gai", "gan", "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua", "guai", "guan", "guang", "gui", "gun", "guo",
        "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng", "kong", "kou", "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo",
        "ha", "hai", "han", "hang", "hao", "he", "hei", "hen", "heng", "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui", "hun", "huo",
        "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu", "ju", "juan", "jue", "jun",
        "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong", "qiu", "qu", "quan", "que", "qun",
        "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing", "xiong", "xiu", "xu", "xuan", "xue", "xun",
        "zha", "zhai", "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai", "zhuan", "zhuang", "zhui", "zhun", "zhuo",
        "cha", "chai", "chan", "chang", "chao", "che", "chen", "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo",
        "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng", "shi", "shou", "shu", "shua", "shuai", "shuan", "shuang", "shui", "shun", "shuo",
        "ran", "rang", "rao", "re", "ren", "reng", "ri", "rong", "rou", "ru", "rua", "ruan", "rui", "run", "ruo",
        "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen", "zeng", "zi", "zong", "zou", "zu", "zuan", "zui", "zun", "zuo",
        "ca", "cai", "can", "cang", "cao", "ce", "cei", "cen", "ceng", "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo",
        "sa", "sai", "san", "sang", "sao", "se", "sei", "sen", "seng", "si", "song", "sou", "su", "suan", "sui", "sun", "suo",
        "ya", "yan", "yang", "yao", "ye", "yi", "yin", "ying", "yo", "yong", "you", "yu", "yuan", "yue", "yun",
        "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu"
    ]

    /// Extracts abbreviated initials (e.g. `"wang chu qi"` / `"wangchuqi"` + `"王楚淇"` -> `"wcq"`)
    /// for 2–6 CJK Han character terms using explicit separators or Mandarin syllable DP.
    public static func extractInitials(pinyin: String, term: String) -> String? {
        let termCount = term.count
        guard (2...6).contains(termCount),
              term.unicodeScalars.count == termCount,
              term.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }) else {
            return nil
        }

        let trimmed = pinyin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.contains(" ") || trimmed.contains("'") {
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "'" })
            if parts.count == termCount,
               parts.allSatisfy({ part in
                   guard let first = part.first else { return false }
                   return first >= "a" && first <= "z"
               }) {
                return String(parts.compactMap(\.first))
            }
        }

        let compact = compactCode(trimmed)
        let n = compact.count
        guard n > termCount, n <= termCount * 6 else { return nil }

        let chars = Array(compact)
        let negInf = Int.min / 4
        var dpScore = Array(repeating: Array(repeating: negInf, count: termCount + 1), count: n + 1)
        var dpPrev = Array(repeating: Array(repeating: -1, count: termCount + 1), count: n + 1)
        dpScore[0][0] = 0

        for cnt in 0..<termCount {
            for i in 0..<n where dpScore[i][cnt] > Int.min / 8 {
                let maxLen = min(6, n - i)
                for len in 1...maxLen {
                    let slice = String(chars[i..<(i + len)])
                    guard mandarinSyllables.contains(slice) else { continue }
                    let nextScore = dpScore[i][cnt] + len * len
                    if nextScore > dpScore[i + len][cnt + 1] {
                        dpScore[i + len][cnt + 1] = nextScore
                        dpPrev[i + len][cnt + 1] = i
                    }
                }
            }
        }

        guard dpScore[n][termCount] > Int.min / 8 else { return nil }

        var initials: [Character] = []
        initials.reserveCapacity(termCount)
        var pos = n
        var cnt = termCount
        while cnt > 0 {
            let prev = dpPrev[pos][cnt]
            guard prev >= 0, prev < pos else { return nil }
            initials.append(chars[prev])
            pos = prev
            cnt -= 1
        }
        guard pos == 0, initials.count == termCount else { return nil }
        return String(initials.reversed())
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

    private func rebuildInitialsBoostLocked() {
        let cutoff = Self.cutoff
        var built: Scores = [:]
        func ingest(_ source: Scores) {
            for (code, terms) in source {
                for (term, score) in terms {
                    guard !isBlockedLocked(code: code, text: term, cutoff: cutoff),
                          let abbr = Self.extractInitials(pinyin: code, term: term),
                          abbr != code,
                          !isBlockedLocked(code: abbr, text: term, cutoff: cutoff) else {
                        continue
                    }
                    let existing = built[abbr]?[term] ?? 0.0
                    if score > existing {
                        built[abbr, default: [:]][term] = score
                    }
                }
            }
        }
        ingest(unigramBoost)
        ingest(localUnigrams)
        initialsBoost = built
    }

    private func rebuildPersonalIndexLocked(_ entries: [SyncedLexiconEntry]) {
        personalEntriesList = entries
        var map: [String: [SyncedLexiconEntry]] = [:]
        var abbrMap: [String: [SyncedLexiconEntry]] = [:]
        for entry in entries {
            let compact = Self.compactCode(entry.pinyin)
            guard !compact.isEmpty else { continue }
            map[compact, default: []].append(entry)
            if let abbr = Self.extractInitials(pinyin: entry.pinyin, term: entry.term), abbr != compact {
                abbrMap[abbr, default: []].append(entry)
            }
        }
        for (k, list) in map {
            map[k] = list.sorted { $0.weight > $1.weight }
        }
        for (k, list) in abbrMap {
            abbrMap[k] = list.sorted { $0.weight > $1.weight }
        }
        personalEntriesByCompactPinyin = map
        personalEntriesByInitials = abbrMap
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
        personalEntriesByInitials = [:]
        initialsBoost = [:]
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
        rebuildInitialsBoostLocked()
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
